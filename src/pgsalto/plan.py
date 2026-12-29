"""Convierte un análisis en una guía de subida, con los comandos de ese servidor concreto."""

from __future__ import annotations

import re
import shlex
from dataclasses import dataclass, field
from datetime import datetime
from itertools import groupby

import psycopg

from .base_datos import Servidor
from .informe import plantilla
from .modelos import SEPARADOR, Hallazgo, Resultado
from .motor import tapar

_CONTRIB = """plpgsql adminpack amcheck autoinc bloom bool_plperl bool_plperlu btree_gin btree_gist citext cube dblink
    dict_int dict_xsyn earthdistance file_fdw fuzzystrmatch hstore hstore_plperl hstore_plperlu hstore_plpython3u
    insert_username intagg intarray isn jsonb_plperl jsonb_plperlu jsonb_plpython3u lo ltree ltree_plpython3u moddatetime
    old_snapshot pageinspect pg_buffercache pg_freespacemap pg_logicalinspect pg_prewarm pg_stat_statements pg_surgery
    pg_trgm pg_visibility pg_walinspect pgcrypto pgrowlocks pgstattuple plperl plperlu plpython3u pltcl pltclu
    postgres_fdw refint seg sslinfo tablefunc tcn tsm_system_rows tsm_system_time unaccent uuid-ossp xml2"""
_GESTIONADOS = {"rds_superuser": "Amazon RDS", "azure_pg_admin": "Azure", "cloudsqlsuperuser": "Google Cloud SQL"}
_ALTER = 'ALTER EXTENSION "{}" UPDATE'
ATOMICAS = """
select case p.prokind when 'p' then 'procedimiento ' else 'función ' end
       || format('%I.%I(%s)', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid))
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where p.prosqlbody is not null and p.oid >= 16384"""
# Lo escrito en los archivos, no lo que vale en esta sesión, que tiene sus propios ajustes.
_AJUSTES = """
select distinct on (lower(name)) name, setting from pg_file_settings where lower(name) not in (
    'data_directory', 'config_file', 'hba_file', 'ident_file', 'external_pid_file', 'cluster_name', 'primary_conninfo',
    'primary_slot_name', 'dynamic_shared_memory_type', 'restore_command') order by lower(name), seqno desc"""
_MUCHO = 100 * 1024**3
_SE_REPONE = ("vista", "índice", "restricción", "agregado", "conversión", "operador")


@dataclass
class Datos:
    """Lo que hay que saber del servidor. None si el usuario no tiene permiso para verlo."""

    de: int
    puerto: int
    carpeta: str | None = None
    acceso: str | None = None  # ruta de pg_hba.conf
    codificacion: tuple[str, str, str] = ("UTF8", "C", "C")  # codificación, lc_collate y lc_ctype
    segmento: int = 16  # tamaño de los archivos WAL, en MB
    superusuario: str = "postgres"
    sumas: bool = True
    replica: bool = False
    gestionado: str | None = None
    bases: list[tuple[str, int]] = field(default_factory=list)
    extensiones: list[tuple[str, str]] = field(default_factory=list)  # (base, extensión)
    replicas: list[str] = field(default_factory=list)
    ranuras: list[tuple[str, str]] = field(default_factory=list)
    suscripciones: int = 0
    tablespaces: list[str] = field(default_factory=list)
    ajustes: list[tuple[str, str, bool]] = field(default_factory=list)  # nombre, valor y si se puede copiar tal cual
    atomicas: set[str] = field(default_factory=set)  # funciones BEGIN ATOMIC
    sin_permiso: list[str] = field(default_factory=list)

    @property
    def tamano(self) -> int:
        return sum(t for _, t in self.bases)


@dataclass
class Paso:
    titulo: str
    texto: str = ""
    ordenes: list[str] = field(default_factory=list)
    sitios: list[str] = field(default_factory=list)


@dataclass
class Fase:
    titulo: str
    nota: str
    pasos: list[Paso]


def leer_datos(s: Servidor, res: Resultado) -> Datos:
    bases = res.bases
    dudosos = {n for h in res.hallazgos if h.lugar.startswith(("archivo ", "parámetro "))
               and (h.regla.gravedad == "alta" or h.regla.cuando == "a_la_vez")
               for n in re.findall(r"\w+", f"{h.lugar} {h.fragmento.partition('=')[0]}")}  # fmt: skip
    con = s.primera.con
    d = Datos(de=s.version, puerto=con.info.port)

    def filas(que: str, sql: str) -> list[tuple]:
        try:
            return con.execute(sql).fetchall()
        except psycopg.Error:
            d.sin_permiso.append(que)
            return []

    if ruta := filas("la carpeta de datos", "select current_setting('data_directory'), current_setting('hba_file')"):
        d.carpeta, d.acceso = ruta[0]
    d.codificacion = filas(
        "", "select pg_encoding_to_char(encoding), datcollate, datctype from pg_database where datname = 'template0'"
    )[0]
    d.segmento = filas("", "select pg_size_bytes(current_setting('wal_segment_size')) / 1024 / 1024")[0][0]
    d.puerto = int(filas("", "select current_setting('port')")[0][0])
    d.sumas = filas("", "select current_setting('data_checksums')")[0][0] == "on"
    d.replica = filas("", "select pg_is_in_recovery()")[0][0]
    d.superusuario = filas("", "select rolname from pg_roles where oid = 10")[0][0]
    roles = {r for (r,) in filas("", "select rolname from pg_roles")}
    d.gestionado = next((n for r, n in _GESTIONADOS.items() if r in roles), None)
    d.bases = filas(
        "el tamaño de las bases", "select datname, pg_database_size(oid) from pg_database where datallowconn order by 2 desc"
    )
    d.replicas = [
        r for (r,) in filas(
            "", "select coalesce(nullif(application_name, ''), 'sin nombre') || coalesce(' en ' || host(client_addr), '') "
            "from pg_stat_replication order by 1")
    ]  # fmt: skip
    d.ranuras = filas("", "select slot_name, slot_type from pg_replication_slots where not temporary order by 1")
    d.tablespaces = [t for (t,) in filas("", "select spcname from pg_tablespace where oid >= 16384 order by 1")]
    d.suscripciones = len(filas("", "select oid from pg_subscription"))
    for nombre, valor in filas("la configuración", _AJUSTES):
        visto = tapar(f"{nombre} = {valor}").partition(" = ")[2]
        d.ajustes.append((nombre, visto.replace("'", "''").replace("\n", " "), visto == valor and nombre not in dudosos))
    for base in bases:
        with s.abrir(base) as b:
            if s.version >= 14:
                d.atomicas |= {f"{base}{SEPARADOR}{f}" for (f,) in b.con.execute(ATOMICAS)}
            d.extensiones += [(base, e) for (e,) in b.con.execute("select extname from pg_extension order by 1")]
    return d


def momento(h: Hallazgo, atomicas: set[str] = frozenset()) -> str:
    """Cuándo hay que arreglarlo. Depende también del objeto.

    PostgreSQL comprueba las vistas y las funciones BEGIN ATOMIC al crearlas, y de las demás funciones solo la cabecera.
    """
    if h.origen != "bd" or h.lugar.startswith("archivo "):
        return "antes" if h.regla.cuando == "bloquea" else h.regla.cuando
    if h.regla.gravedad == "alta" and (h.lugar in atomicas or re.search(r"(^|» )vista ", h.lugar)):
        return "bloquea"
    if h.regla.cuando == "bloquea" and h.linea and not re.match(r"SET \S+ TO .*[^;]$", h.fragmento):
        return "antes"
    return h.regla.cuando


def _sitio(h: Hallazgo) -> str:
    return h.lugar + (f", línea {h.linea}" if h.linea else "")


def _por_regla(hs: list[Hallazgo]) -> list[Paso]:
    return [
        Paso(r.titulo, r.arreglo, sitios=list(dict.fromkeys(map(_sitio, g)))) for r, g in groupby(hs, key=lambda h: h.regla)
    ]


def _legible(n: int) -> str:
    for unidad in ("bytes", "kB", "MB", "GB"):
        if n < 1024:
            return f"{n:.0f} {unidad}"
        n /= 1024
    return f"{n:.1f} TB".replace(".", ",")


class _Instalacion:
    """Los comandos de cada forma de instalar PostgreSQL."""

    def __init__(self, d: Datos, a: int):
        self.d, self.a = d, a
        self.docker = bool(re.fullmatch(r"/var/lib/postgresql/(data|\d+/docker)", d.carpeta or ""))
        self.debian = not self.docker and re.fullmatch(rf"/var/lib/postgresql/{d.de}/([\w.-]+)", d.carpeta or "")
        self.redhat = d.carpeta == f"/var/lib/pgsql/{d.de}/data"
        self.cluster = self.debian[1] if self.debian else "main"
        if self.debian:
            self.bin = "/usr/lib/postgresql/{}/bin"
            self.nueva = f"/var/lib/postgresql/{a}/{self.cluster}"
        elif self.redhat:
            self.bin, self.nueva = "/usr/pgsql-{}/bin", f"/var/lib/pgsql/{a}/data"
        else:
            self.bin, self.nueva = "/RUTA/BINARIOS/{}", f"/RUTA/DATOS/{a}"
        self.vieja = shlex.quote(d.carpeta or f"/RUTA/DATOS/{d.de}")
        self.usuario = "" if d.superusuario == "postgres" else f" -U {shlex.quote(d.superusuario)}"
        self.quien = self.usuario + (f" -p {d.puerto}" if d.puerto != 5432 else "")
        self.sumas = " --no-data-checksums" if not d.sumas and a >= 18 else " --data-checksums" if d.sumas and a < 18 else ""
        self.opciones = self.sumas + (f" --wal-segsize={d.segmento}" if d.segmento != 16 else "") + self.usuario
        if a < 16:  # desde la 16, pg_upgrade los pasa solo
            codificacion, orden, tipo = map(shlex.quote, d.codificacion)
            self.opciones += f" -E {codificacion} --lc-collate={orden} --lc-ctype={tipo}"

    def como(self, orden: str) -> str:
        return f"docker exec -i NUEVO {orden}" if self.docker else f"sudo -iu postgres {orden}"

    def en_docker(self) -> tuple[list[Paso], list[Paso], list[str]]:
        """La imagen oficial solo trae una versión, así que hay que volcar y cargar. Devuelve ensayo, subida y vuelta."""
        su, a = shlex.quote(self.d.superusuario), self.a
        volcar = f"docker exec ACTUAL pg_dumpall -U {su} > copia.sql"
        nuevo = (f"docker run -d --name NUEVO -e POSTGRES_USER={su} -e POSTGRES_PASSWORD=TEMPORAL "
                 f"-v DATOS_NUEVOS:/var/lib/postgresql{'' if a >= 18 else '/data'}")  # fmt: skip
        # Mientras se prepara solo escucha en el socket: por TCP responde cuando ya está listo.
        esperar = f"until docker exec NUEVO pg_isready -q -h 127.0.0.1 -U {su}; do sleep 1; done"
        cargar = f"docker exec -i NUEVO psql -q -U {su} -d postgres < copia.sql > /dev/null 2> errores.txt"
        nota = "En errores.txt solo debería salir que el superusuario y su base ya existen."
        ensayo = [Paso("Ensaya la subida con una copia", f"Cambia ACTUAL por el nombre de tu contenedor. {nota}",
                       [volcar, f"{nuevo} postgres:{a}", esperar, cargar, "cat errores.txt", "docker rm -f NUEVO",
                        "docker volume rm DATOS_NUEVOS"])]  # fmt: skip
        dia = [Paso("Vuelca los datos y para el contenedor antiguo", "", [volcar, "docker stop ACTUAL"]),
               Paso("Crea el contenedor nuevo", "Con un volumen nuevo: no reutilices el antiguo. Añade tus redes y ajustes.",
                    [f"{nuevo} -p {self.d.puerto}:5432 postgres:{a}"]),
               Paso("Carga los datos", nota, [esperar, cargar, "cat errores.txt"])]  # fmt: skip
        return ensayo, dia, ["docker stop NUEVO", "docker start ACTUAL"]

    def instalar(self) -> list[str]:
        if self.debian:
            return [f"sudo apt update && sudo apt install postgresql-{self.a}", "pg_lsclusters"]
        if self.redhat:
            return [f"sudo dnf install postgresql{self.a}-server postgresql{self.a}-contrib"]
        return []

    def initdb(self, carpeta: str) -> str:
        return self.como(f"{self.bin.format(self.a)}/initdb -D {carpeta}{self.opciones}")

    def pg_upgrade(self, carpeta: str, extra: str = "") -> str:
        # Debian guarda la configuración fuera de la carpeta de datos, y pg_upgrade necesita esa ruta.
        vieja = f"/etc/postgresql/{self.d.de}/{self.cluster}" if self.debian else self.vieja
        return self.como(
            f"{self.bin.format(self.a)}/pg_upgrade{extra}{self.usuario} -b {self.bin.format(self.d.de)} "
            f"-B {self.bin.format(self.a)} -d {vieja} -D {carpeta}"
        )

    def comprobar(self) -> list[str]:
        prueba = f"{self.nueva}-comprobacion"
        return [self.initdb(prueba), self.pg_upgrade(prueba, " --check"), self.como(f"rm -r {prueba}")]

    def subir(self) -> list[Paso]:
        d, a = self.d, self.a
        if self.debian:
            return [Paso(
                "Sube el servidor",
                "Copia los datos, traslada la configuración, cambia el puerto y recalcula las estadísticas. Si falla, vuelve a "
                "arrancar el servidor antiguo.",
                [f"sudo pg_upgradecluster -m upgrade -v {a} {d.de} {self.cluster}", "pg_lsclusters"],
            )]  # fmt: skip
        parar = [f"sudo systemctl stop postgresql-{d.de}"] if self.redhat else [
            self.como(f"{self.bin.format(d.de)}/pg_ctl -D {self.vieja} -m fast stop")]  # fmt: skip
        arrancar = [f"sudo systemctl enable --now postgresql-{a}"] if self.redhat else [
            self.como(f"{self.bin.format(a)}/pg_ctl -D {self.nueva} -l {self.nueva}/arranque.log start")]  # fmt: skip
        if self.redhat:
            arrancar.append(f"sudo systemctl disable postgresql-{d.de}")
        acceso = shlex.quote(d.acceso or f"{d.carpeta or f'/RUTA/DATOS/{d.de}'}/pg_hba.conf")
        pasos = [Paso("Crea el servidor nuevo, vacío", "", [self.initdb(self.nueva)])]
        if d.ajustes:
            lineas = [f"{'' if vale else '# revisar: '}{n} = '{v}'" for n, v, vale in d.ajustes]
            pasos.append(Paso(
                "Pasa tu configuración al servidor nuevo",
                "No copies el archivo entero: puede tener parámetros que ya no existen. Los que hay que revisar van desactivados.",
                ["\n".join([self.como(f"tee -a {self.nueva}/postgresql.conf <<'FIN'"), *lineas, "FIN"])],
            ))  # fmt: skip
        else:
            pasos.append(Paso("Pasa tu configuración al servidor nuevo", "No he podido leerla: tendrás que hacerlo a mano."))
        pasos += [
            Paso("Para el servidor antiguo", "", parar),
            Paso("Sube los datos", "Los copia, así que el servidor antiguo queda intacto.", [self.pg_upgrade(self.nueva)]),
            Paso("Copia las reglas de acceso", "Después de subir: antes podrían impedir que pg_upgrade entre.",
                 [self.como(f"cp {acceso} {self.nueva}/pg_hba.conf")]),
            Paso("Arranca el nuevo", "", arrancar),
        ]
        return pasos

    def estadisticas(self) -> list[Paso]:
        if self.debian:
            return []
        if self.docker:
            orden = f"vacuumdb -U {shlex.quote(self.d.superusuario)} --all --analyze-only"
            return [Paso("Calcula las estadísticas", "Sin ellas las consultas van lentas.", [self.como(orden)])]
        orden = f"{self.bin.format(self.a)}/vacuumdb{self.quien} --all "
        ordenes = ["--analyze-in-stages"] if self.a < 18 else ["--analyze-in-stages --missing-stats-only", "--analyze-only"]
        return [Paso("Calcula las estadísticas", "Sin ellas las consultas van lentas.", [self.como(orden + x) for x in ordenes])]

    def volver(self) -> list[str]:
        d, a, c = self.d, self.a, self.cluster
        if self.debian:
            return [
                f"sudo pg_ctlcluster {a} {c} stop",
                f"sudo pg_conftool {a} {c} set port {d.puerto + 1000}",
                f"sudo pg_conftool {d.de} {c} set port {d.puerto}",
                f"echo auto | sudo tee /etc/postgresql/{d.de}/{c}/start.conf",
                f"sudo pg_ctlcluster {d.de} {c} start",
            ]
        if self.redhat:
            return [f"sudo systemctl disable --now postgresql-{a}", f"sudo systemctl enable --now postgresql-{d.de}"]
        return [
            self.como(f"{self.bin.format(a)}/pg_ctl -D {self.nueva} -m fast stop"),
            self.como(f"{self.bin.format(d.de)}/pg_ctl -D {self.vieja} start"),
        ]

    def limpiar(self) -> list[str]:
        if self.debian:
            return [f"sudo pg_dropcluster {self.d.de} {self.cluster}"]
        return [self.como(f"rm -r {self.vieja}")] if self.d.carpeta else []


def crear(res: Resultado, d: Datos) -> list[Fase]:
    a, ins = res.a, _Instalacion(d, res.a)
    por = {m: [] for m in ("bloquea", "antes", "a_la_vez", "despues", "dia")}
    for h in res.hallazgos:
        if h.estado == "pendiente":
            por[momento(h, d.atomicas)].append(h)
    ajenas = sorted({e for _, e in d.extensiones} - set(_CONTRIB.split()))

    antes = []
    if ajenas:
        antes.append(Paso(
            f"Consigue estas extensiones para PostgreSQL {a}",
            "No vienen con PostgreSQL. Si no están instaladas en el servidor nuevo, pg_upgrade se para. pgsalto no conoce sus "
            "cambios: lee sus notas.", sitios=ajenas,
        ))  # fmt: skip
    antes += _por_regla(por["antes"])
    if res.manuales:
        antes.append(Paso(
            f"Lee los {len(res.manuales)} cambios que no se pueden detectar solos", "Descarta los que no te afecten.",
            sitios=[f"PostgreSQL {r.version}: {r.titulo}" for r in res.manuales],
        ))  # fmt: skip

    copia = _legible(d.tamano) if d.bases else "lo que ocupen tus bases"
    en_docker = ins.en_docker() if ins.docker and not d.gestionado else None
    ensayo = [Paso(
        "Haz una copia de seguridad y comprueba que se restaura",
        "" if d.gestionado or en_docker else "Cambia /RUTA/COPIA por un disco distinto al de los datos.",
        [] if d.gestionado or en_docker else [
            ins.como(f"pg_basebackup{ins.quien} -D /RUTA/COPIA -Ft -z -X stream -P"),
            ins.como(f"pg_dumpall{ins.quien} --schema-only -f /RUTA/COPIA/esquema.sql"),
        ],
    )]  # fmt: skip
    if en_docker:
        ensayo += en_docker[0]
    elif not d.gestionado:
        ensayo += [
            Paso(f"Instala PostgreSQL {a} junto al actual", "No toca el servidor en marcha." + (
                f" Si pg_lsclusters enseña uno {a} recién creado, bórralo con: sudo pg_dropcluster --stop {a} {ins.cluster}"
                if ins.debian else ""), ins.instalar()),
            Paso("Comprueba que puede subir", "Se puede hacer con el servidor en marcha: no cambia nada. El último comando borra la "
                 "carpeta de prueba: ejecútalo también si la comprobación falla.", ins.comprobar()),
            Paso("Ensaya la subida entera en otra máquina con esa copia",
                 "Es la única forma fiable de saber cuánto tiempo estará parado y de probar tu aplicación."),
        ]  # fmt: skip

    if d.gestionado:
        dia = [Paso(
            f"Lanza la actualización desde la consola de {d.gestionado}",
            "Haz antes una instantánea. Si ofrece una subida con copia paralela (azul/verde), úsala: el corte es menor.",
        )]  # fmt: skip
    elif en_docker:
        dia = [Paso("Para la aplicación", "Lo que se escriba durante la subida se perdería."), *en_docker[1]]
    else:
        dia = [Paso(
            "Comprueba el espacio libre",
            f"Hacen falta {copia} libres, además de lo que ya ocupa."
            + (" Con tantos datos, valora --link: es casi inmediato, pero no podrás volver al servidor antiguo una vez arranques "
               "el nuevo." if d.tamano > _MUCHO else ""), ["df -h " + ins.vieja],
        ), Paso("Para la aplicación", "Lo que se escriba durante la subida se perdería."), *ins.subir()]  # fmt: skip
    if por["a_la_vez"]:
        dia += [Paso("Despliega los cambios de la fase 3", "Solo funcionan en la versión nueva.")]
    dia.append(Paso("Arranca la aplicación y prueba lo importante"))

    despues = [] if d.gestionado else ins.estadisticas()
    repuestos = [h for h in por["bloquea"] if h.lugar.split(" » ")[-1].startswith(_SE_REPONE)]
    if repuestos:
        despues.append(Paso("Vuelve a crear, ya corregido, lo que quitaste", sitios=list(dict.fromkeys(h.lugar for h in repuestos))))
    propias = sorted((b, e) for b, e in d.extensiones if e not in ("plpgsql", "adminpack", "old_snapshot"))
    if propias and not en_docker:
        despues.append(Paso(
            "Actualiza las extensiones", "Si alguna ya está al día, solo avisa.",
            [ins.como(f"psql{ins.quien} -d {shlex.quote(b)} -c '{_ALTER.format(e)}'") for b, e in propias],
        ))  # fmt: skip
    if d.replicas:
        despues.append(Paso(
            "Vuelve a crear las réplicas", "pg_upgrade no las sube. Créalas de nuevo con pg_basebackup.", sitios=d.replicas))
    logicas = [n for n, tipo in d.ranuras if tipo == "logical"]
    perdidas = [n for n, tipo in d.ranuras if tipo == "physical" or d.de < 17]
    if perdidas:
        despues.append(Paso("Vuelve a crear las ranuras de replicación", "No se conservan en esta subida.", sitios=perdidas))
    if len(perdidas) < len(d.ranuras) and logicas:
        ensayo.append(Paso(
            "Revisa las ranuras lógicas", "Desde la 17 se conservan, si están al día y el servidor nuevo tiene wal_level = logical.",
            sitios=logicas))  # fmt: skip
    if d.suscripciones:
        despues.append(Paso("Revisa las suscripciones", f"Hay {d.suscripciones}. Comprueba que siguen recibiendo datos."))
    despues += _por_regla([h for h in por["despues"] if h.regla.gravedad != "info"])
    if info := {h.regla.titulo: h.regla.arreglo for h in por["despues"] if h.regla.gravedad == "info"}:
        despues.append(Paso("Ten en cuenta estos valores nuevos", sitios=[f"{t}. {x}" for t, x in info.items()]))
    if not d.gestionado and not en_docker and ins.limpiar():
        despues.append(Paso(
            "Borra el servidor antiguo cuando ya no lo necesites",
            "Espera al menos unos días. Después ya no podrás volver atrás.", ins.limpiar()))  # fmt: skip

    vuelta = [Paso(
        "Restaura la instantánea" if d.gestionado else f"Vuelve a arrancar PostgreSQL {d.de}",
        "Se pierde lo que se haya escrito desde la subida. Si es importante, expórtalo antes. Deshaz también los cambios de la "
        "fase 3.", [] if d.gestionado else en_docker[2] if en_docker else ins.volver(),
    )]  # fmt: skip
    fases = [
        Fase("1. Lo que impide subir", "Mientras quede algo de esto, la actualización falla. Guarda la definición de lo que "
             "quites para volver a crearlo después.", _por_regla(por["bloquea"])),
        Fase("2. Arreglar ya", f"Estos cambios también funcionan en PostgreSQL {d.de}, así que puedes desplegarlos sin prisa "
             "antes de subir.", antes),
        Fase("3. Dejar preparado", "No funcionan en la versión actual. Tenlos listos para desplegarlos el día de la subida.",
             _por_regla(por["a_la_vez"])),
        Fase("4. Ensayar", "", ensayo),
        Fase("5. El día de la subida", "", dia),
        Fase("6. Después", "", despues),
        Fase("7. Si algo sale mal", "", vuelta),
    ]  # fmt: skip
    return fases


def avisos(d: Datos, res: Resultado) -> list[str]:
    r = []
    if d.replica:
        r.append("Este servidor es una réplica. La subida se hace en el principal: repite el plan allí.")
    ins = _Instalacion(d, res.a)
    if ins.docker and not d.gestionado:
        r.append("Parece la imagen oficial de Docker. Cambia ACTUAL, NUEVO y DATOS_NUEVOS por tus nombres.")
    elif not d.gestionado and not (ins.debian or ins.redhat):
        r.append("No reconozco cómo está instalado PostgreSQL. Cambia las rutas que empiezan por /RUTA.")
    if d.tablespaces:
        r.append(f"Hay tablespaces ({', '.join(d.tablespaces)}). Cada uno necesita espacio libre en su propio disco.")
    r += [f"No tengo permiso para ver {que}. Repite el plan con un superusuario." for que in d.sin_permiso if que]
    r += [f"Sin comprobar: {f'{x.titulo}, ' if x else ''}{motivo}" for x, motivo in res.no_comprobadas]
    return r


def resumen(d: Datos, res: Resultado, fases: list[Fase]) -> str:
    n = len(fases[0].pasos)
    estado = f"Todavía no puede subir: {'hay un problema' if n == 1 else f'hay {n} problemas'} por resolver." if n else (
        "No he encontrado nada que impida subir. Confírmalo con la comprobación de la fase 4.")  # fmt: skip
    return f"{estado} {len(d.bases)} {'base' if len(d.bases) == 1 else 'bases'}, {_legible(d.tamano)}." if d.bases else estado


def markdown(res: Resultado, nombre: str, d: Datos, fases: list[Fase]) -> str:
    t = [f"# Plan para subir {nombre} de PostgreSQL {res.de} a {res.a}", "", resumen(d, res, fases), ""]
    t += [f"> {x}\n" for x in avisos(d, res)]
    for f in fases:
        t += [f"## {f.titulo}", ""]
        if not f.pasos:
            t += ["Nada que hacer.", ""]
            continue
        if f.nota:
            t += [f.nota, ""]
        for p in f.pasos:
            t.append(f"- [ ] **{p.titulo}**" + (f"  \n      {p.texto}" if p.texto else ""))
            t += [f"      - `{s}`" for s in p.sitios]
            if p.ordenes:
                t += ["", "```shell", *p.ordenes, "```", ""]
        t.append("")
    return "\n".join(t)


def html(res: Resultado, nombre: str, d: Datos, fases: list[Fase]) -> str:
    return plantilla("plan.html").render(
        res=res, nombre=nombre, fases=fases, avisos=avisos(d, res), resumen=resumen(d, res, fases),
        bloqueado=bool(fases[0].pasos), fecha=datetime.now().strftime("%d/%m/%Y %H:%M"),
    )  # fmt: skip
