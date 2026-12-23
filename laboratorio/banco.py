"""Banco de pruebas: sube de versión una base de verdad, con pg_upgrade, y lo compara con lo que dice pgsalto.

    python laboratorio/banco.py --de 14 --a 19 [--json salida.json] [--laboratorio CARPETA]

Lee vNN/bd.sql y vNN/casos.yaml. Todo ocurre en un contenedor propio que se borra al terminar.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from collections import Counter
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Self

import psycopg
import yaml

AQUI = Path(__file__).resolve().parent
BASE = "laboratorio"
MAX_VUELTAS = 15  # pg_upgrade se para en el primer problema: se retira y se repite, como mucho estas veces
CONF = """
listen_addresses = '*'
unix_socket_directories = '/tmp'
fsync = off
wal_level = logical
max_prepared_transactions = 10
"""


class ErrorBanco(Exception):
    """El banco no ha podido hacer su trabajo. No es un resultado de la subida."""


@dataclass
class Caso:
    id: str
    objeto: str
    clase: str
    desde: int | None = None
    ejecutar: str | None = None
    bloquea_upgrade: bool = False
    motivo: str = ""
    fuente: str = ""
    antes: dict | None = None
    despues: dict | None = None
    via: str = "pg_upgrade"  # por dónde llegó a la versión nueva el servidor que ha dado «despues»
    comparacion: str = "sin ejecutar"
    bloqueos: list[str] = field(default_factory=list)
    errores_restaurar: list[str] = field(default_factory=list)
    real: str = ""
    hallazgos: list[dict] = field(default_factory=list)


@dataclass
class Motivo:
    """Algo que impide terminar pg_upgrade."""

    fase: str  # --check, pg_upgrade o restauración
    texto: str
    objetos: list[str] = field(default_factory=list)


@dataclass
class ErrorCarga:
    clase: int
    oid: int
    tipo: str
    error: str
    objeto: str = ""
    previo: bool = False  # también falla al restaurar en la versión antigua


# --- Docker y servidores ---


def _docker(*args: str, entrada: bytes | None = None, plazo: int = 900) -> subprocess.CompletedProcess:
    # En bytes: en modo texto, Windows cambiaría los saltos de línea de lo que se envía.
    try:
        p = subprocess.run(["docker", *args], check=False, input=entrada, capture_output=True, timeout=plazo)
    except FileNotFoundError as e:
        raise ErrorBanco("Hace falta Docker.") from e
    except subprocess.TimeoutExpired as e:
        raise ErrorBanco(f"docker {args[0]} no ha terminado en {plazo} s.") from e
    p.stdout, p.stderr = (x.decode("utf-8", "replace") for x in (p.stdout, p.stderr))
    return p


def _exigir(p: subprocess.CompletedProcess, que: str) -> str:
    if p.returncode:
        raise ErrorBanco(f"{que}: {(p.stderr + p.stdout).strip()[-1500:]}")
    return p.stdout


class Contenedor:
    """El servidor antiguo (o su copia) escucha en 5432 y el nuevo en 5433."""

    def __init__(self, de: int, a: int):
        self.de, self.a = de, a
        self.imagen = f"pgsalto-banco:{de}-{a}"
        self.nombre = f"pgsalto-banco-{de}-{a}-{uuid.uuid4().hex[:8]}"
        self.puertos: dict[int, int] = {}
        self.checksums = False

    def __enter__(self) -> Self:
        if _docker("image", "inspect", self.imagen).returncode:
            print(f"Construyendo {self.imagen} (solo la primera vez)...")
            receta = (AQUI / "Dockerfile").read_bytes()
            orden = (
                "build",
                "-t",
                self.imagen,
                "--build-arg",
                f"DE={self.de}",
                "--build-arg",
                f"A={self.a}",
                "-",
            )
            _exigir(_docker(*orden, entrada=receta, plazo=1800), "No se pudo construir la imagen")
        try:
            _exigir(
                _docker("run", "-d", "--rm", "--init", "--name", self.nombre, "--shm-size", "256m",
                        "-p", "127.0.0.1::5432", "-p", "127.0.0.1::5433", "--entrypoint", "sleep",
                        self.imagen, "infinity"),
                "No se pudo arrancar el contenedor",
            )  # fmt: skip
            for interno in (5432, 5433):
                salida = _exigir(_docker("port", self.nombre, str(interno)), "Sin puerto publicado")
                self.puertos[interno] = int(salida.split()[0].rsplit(":", 1)[1])
        except BaseException:
            self.__exit__()
            raise
        return self

    def __exit__(self, *_) -> None:
        _docker("rm", "-f", "-v", self.nombre)

    def sh(self, orden: str, entrada: bytes | None = None) -> subprocess.CompletedProcess:
        prologo = (
            f"V=/usr/lib/postgresql/{self.de}/bin; N=/usr/lib/postgresql/{self.a}/bin; export PGHOST=/tmp; "
        )
        opciones = ("exec", *(("-i",) if entrada is not None else ()), "-u", "postgres", self.nombre)
        return _docker(*opciones, "bash", "-c", prologo + orden, entrada=entrada)

    def crear(self, carpeta: str, nuevo: bool) -> None:
        """initdb con las opciones de fábrica, salvo que las sumas de comprobación deben coincidir."""
        opcion = ""
        if nuevo and self.checksums:
            opcion = "--data-checksums"
        elif nuevo and self.a >= 18:
            opcion = "--no-data-checksums"
        conf = f"{CONF}port = {5433 if nuevo else 5432}\n".encode()
        orden = (
            f"rm -rf {carpeta} && ${'N' if nuevo else 'V'}/initdb -D {carpeta}"
            f" -U postgres -A trust --no-sync {opcion}"
            f" && echo 'host all all all trust' >> {carpeta}/pg_hba.conf && cat >> {carpeta}/postgresql.conf"
        )
        _exigir(self.sh(orden, conf), f"No se pudo crear el clúster {carpeta}")

    def arrancar(self, carpeta: str, nuevo: bool) -> None:
        binarios = "$N" if nuevo else "$V"
        # Si no se redirige, docker exec espera a que el servidor cierre la salida.
        orden = f"{binarios}/pg_ctl -D {carpeta} -l {carpeta}.log -w start >/dev/null 2>&1"
        orden += f" || (tail -20 {carpeta}.log; false)"
        _exigir(self.sh(orden), f"No ha arrancado {carpeta}")

    def parar(self, carpeta: str) -> None:
        _exigir(self.sh(f"$V/pg_ctl -D {carpeta} -m fast -w stop"), f"No se ha podido parar {carpeta}")

    def dsn(self, nuevo: bool, base: str = BASE) -> str:
        return f"postgresql://postgres@127.0.0.1:{self.puertos[5433 if nuevo else 5432]}/{base}"

    def conectar(self, nuevo: bool, base: str = BASE) -> psycopg.Connection:
        for intento in range(10):
            try:
                return psycopg.connect(
                    self.dsn(nuevo, base),
                    connect_timeout=10,
                    options="-c statement_timeout=30000",
                    client_encoding="UTF8",
                )
            except psycopg.OperationalError:
                if intento == 9:
                    raise
                time.sleep(0.5)  # el puerto publicado puede tardar un instante


# --- Casos ---


def leer_casos(ruta: Path) -> list[Caso]:
    datos = yaml.safe_load(ruta.read_text(encoding="utf-8")) or []
    try:
        casos = [Caso(**d) for d in datos]
    except TypeError as e:
        raise ErrorBanco(f"{ruta}: {e}") from e
    repetidos = [i for i, n in Counter(c.id for c in casos).items() if n > 1]
    malos = [c.id for c in casos if c.clase not in ("rompe", "cambia", "sano")]
    if repetidos or malos:
        raise ErrorBanco(f"{ruta}: identificadores repetidos {repetidos}, clase no válida en {malos}")
    return casos


def _ejecutar(con: psycopg.Connection, sql: str) -> dict:
    try:
        cur = con.execute(sql)
        while cur.nextset():
            pass
        fila = cur.fetchone() if cur.description else None
        r = {"valor": None if fila is None or fila[0] is None else str(fila[0])}
    except psycopg.Error as e:
        r = {"sqlstate": e.sqlstate or "?", "error": str(e).strip().splitlines()[0]}
    if not con.closed:
        con.rollback()
    return r


def ejecutar_casos(cont: Contenedor, casos: list[Caso], nuevo: bool) -> dict[str, dict]:
    resultados = {}
    con = cont.conectar(nuevo)
    try:
        for c in casos:
            if c.ejecutar:
                resultados[c.id] = _ejecutar(con, c.ejecutar)
                if con.closed:  # el caso ha tumbado la sesión
                    con = cont.conectar(nuevo)
    finally:
        con.close()
    return resultados


def repetir_casos(cont: Contenedor, casos: list[Caso], restaurado: bool, copia: bool) -> None:
    """Ejecuta los casos en la versión nueva.

    Un volcado puede fallar por motivos ajenos a la subida, como datos mal codificados. Por eso, si se pudo
    subir la copia con pg_upgrade, vale su resultado, salvo en los casos afectados por lo que se le quitó.
    """
    nuevos = ejecutar_casos(cont, casos, True)
    for c in casos:
        c.despues, c.via = nuevos.get(c.id), "restauración" if restaurado else "pg_upgrade"
    if not (restaurado and copia):
        return
    cont.parar("nuevo")
    cont.arrancar("copia", False)
    recortados = ejecutar_casos(cont, casos, False)
    cont.arrancar("nuevo_copia", True)
    subidos = ejecutar_casos(cont, casos, True)
    for c in casos:
        if c.antes and comparar(c.antes, recortados[c.id]) in ("igual", "inestable"):
            c.despues, c.via = subidos[c.id], "pg_upgrade"


def _firma(r: dict) -> tuple:
    return ("error", r["sqlstate"]) if "sqlstate" in r else ("valor", r["valor"])


def comparar(antes: dict | None, despues: dict | None) -> str:
    if antes is None or despues is None:
        return "sin ejecutar"
    if "sqlstate" in despues and "sqlstate" not in antes:
        return "error"
    if antes.get("inestable"):
        return "inestable"
    return "igual" if _firma(antes) == _firma(despues) else "distinto"


def _plano(texto: str) -> str:
    """Quita comillas y argumentos, y escribe «trigger x en s.t» también como s.x."""
    texto = texto.replace('"', "")
    while (corto := re.sub(r"\([^()]*\)", " ", texto)) != texto:
        texto = corto
    m = re.search(r"(\S+) (?:en|on) (?:([^\s.]+)\.)?\S+$", texto.strip())
    return f"{texto} | {m[2] or 'public'}.{m[1]}" if m else texto


def nombra(texto: str, objeto: str) -> bool:
    """El texto contiene el nombre del objeto como identificador completo."""
    objeto = _plano(objeto).split(" | ")[0].strip()
    plano = _plano(texto).strip()
    if re.search(rf"(?<![\w.$]){re.escape(objeto)}(?![\w$])", plano, re.IGNORECASE):
        return True
    # Los nombres sin esquema (extensiones, roles, lo que está en el search_path) se comparan enteros.
    corto = re.escape(objeto.rsplit(".", 1)[-1])
    return bool(re.fullmatch(rf"([^\W\d]+ )*{corto}", plano, re.IGNORECASE))


def analizar(cont: Contenedor) -> dict:
    with tempfile.TemporaryDirectory(prefix="pgsalto-banco-") as d:
        ruta = Path(d) / "informe.json"
        entorno = {k: v for k, v in os.environ.items() if not k.startswith("PGSALTO_")}
        entorno |= {"PYTHONPATH": str(AQUI.parent / "src"), "PYTHONUTF8": "1", "PYTHONDONTWRITEBYTECODE": "1"}
        orden = [sys.executable, "-m", "pgsalto", "analizar", "--bd", cont.dsn(False), "--a", str(cont.a)]
        p = subprocess.run(
            [*orden, "--json", str(ruta)], check=False, capture_output=True, env=entorno, timeout=600
        )
        if p.returncode or not ruta.exists():
            raise ErrorBanco(
                f"pgsalto ha fallado: {(p.stderr + p.stdout).decode('utf-8', 'replace')[-1500:]}"
            )
        return json.loads(ruta.read_text(encoding="utf-8"))


# --- Volcado y restauración ---


def _errores_restaurar(salida: str) -> list[ErrorCarga]:
    """Lee la salida de pg_restore -v. Sin -v, las versiones nuevas no dicen de qué objeto es cada error."""
    errores, toc = [], (0, 0, "")
    for linea in salida.splitlines():
        if m := re.search(r"from TOC entry \d+; (\d+) (\d+) (.*)", linea):
            toc = (int(m[1]), int(m[2]), m[3])
        elif m := re.search(r"pg_restore: error: (?:could not execute query: )?(?:ERROR:\s*)?(.*)", linea):
            errores.append(ErrorCarga(*toc, m[1]))
    return errores


def _identificar(con: psycopg.Connection, e: ErrorCarga) -> tuple[str, str]:
    """Tipo y nombre completo, con el catálogo antiguo. Los datos de una tabla vienen con la clase 0."""
    if not e.oid:
        return "", e.tipo
    consulta = "select type, identity from pg_identify_object(%s::oid, %s::oid, 0)"
    try:
        fila = con.execute(consulta, (e.clase or 1259, e.oid)).fetchone()
    except psycopg.Error:  # ya no está: cayó en cascada al quitar otro
        con.rollback()
        fila = None
    return (fila[0] or "", fila[1] or e.tipo) if fila else ("", e.tipo)


def _errores_globales(cont: Contenedor, salida: str) -> list[str]:
    """Errores de psql al cargar roles y parámetros, con la orden que falla: el mensaje no nombra el rol."""
    errores = []
    for archivo, linea, error in re.findall(r"psql:(\S+?):(\d+): (?:ERROR|FATAL):\s*(.*)", salida):
        if 'role "postgres" already exists' not in error:
            orden = cont.sh(f"sed -n {linea}p {archivo}").stdout.strip()
            errores.append(f"{error}: {orden}" if " SET " in orden else error)
    return errores


def volcar_y_restaurar(cont: Contenedor) -> tuple[list[str], list[ErrorCarga]]:
    """Alternativa cuando pg_upgrade se niega. Devuelve los errores de los roles y los de los objetos."""
    cont.arrancar("viejo", False)
    cont.crear("nuevo", True)
    cont.arrancar("nuevo", True)
    # Primero en la versión antigua: lo que ya falla ahí no es culpa de la subida.
    volcar = f"pg_dump -p 5432 -Fc --lock-wait-timeout=30s -d {BASE}"
    _exigir(cont.sh(f"$V/{volcar} -f control.dump && $V/createdb -p 5432 banco_control"), "Falla el volcado")
    salida = cont.sh("$V/pg_restore -v -p 5432 -d banco_control control.dump").stderr
    control = {e.error for e in _errores_restaurar(salida)}
    _exigir(cont.sh("$V/dropdb -p 5432 banco_control"), "No se pudo borrar la base de control")

    _exigir(cont.sh("$N/pg_dumpall -p 5432 --globals-only -f globales.sql"), "Falla el volcado de los roles")
    globales = _errores_globales(cont, cont.sh("$N/psql -X -q -p 5433 -d postgres -f globales.sql").stderr)
    _exigir(cont.sh(f"$N/{volcar} -f base.dump"), "Falla el volcado con la versión nueva")
    errores = _errores_restaurar(cont.sh("$N/pg_restore -v -p 5433 -C -d postgres base.dump").stderr)
    with cont.conectar(False) as con:
        for e in errores:
            e.objeto, e.previo = _identificar(con, e)[1], e.error in control
    cont.parar("viejo")
    return globales, errores


# --- pg_upgrade ---


@dataclass
class Fallo:
    """Lo que deja pg_upgrade cuando no termina."""

    salida: str
    listas: str  # archivos .txt con los objetos problemáticos
    registros: str
    globales: list[str]


def _pg_upgrade(cont: Contenedor, viejo: str, nuevo: str, *extra: str) -> Fallo | None:
    if cont.a >= 15:
        extra = ("--no-sync", *extra)
    p = cont.sh(
        f"rm -rf trabajo && mkdir trabajo && cd trabajo && $N/pg_upgrade -U postgres -b $V -B $N"
        f" -d /banco/{viejo} -D /banco/{nuevo} {' '.join(extra)}"
    )
    if p.returncode == 0:
        return None
    # Hasta la 14 los deja en la carpeta de trabajo y después, dentro del clúster nuevo.
    buscar = f"find trabajo {nuevo}/pg_upgrade_output.d -type f"
    listas = cont.sh(f"{buscar} -name '*.txt' -exec cat {{}} + 2>/dev/null").stdout
    registros = cont.sh(
        rf"{buscar} \( -name 'pg_upgrade_dump_*.log' -o -name pg_upgrade_utility.log \)"
        " -exec cat {} + 2>/dev/null"
    ).stdout
    return Fallo(p.stdout + p.stderr, listas, registros, _errores_globales(cont, registros))


def _explicar(fallo: Fallo) -> tuple[Motivo, list[ErrorCarga]]:
    """Resume por qué se ha parado pg_upgrade y qué objetos nombra."""
    if "If pg_upgrade fails after this point" in fallo.salida:
        errores = _errores_restaurar(fallo.registros)
        mensajes = fallo.globales + [e.error for e in errores]
        texto = mensajes[0] if mensajes else re.sub(r"\s+", " ", fallo.salida)[-400:]
        # Parámetros de un rol o de la base que la versión nueva no admite.
        ordenes = "\n".join([*fallo.globales, fallo.registros])
        parametros = re.findall(r'ALTER (?:ROLE|DATABASE) [^\n]*? SET "?([\w.]+)"? TO', ordenes)
        return Motivo("pg_upgrade", texto, parametros), errores
    # Fuera los pasos correctos, los títulos y la ruta del archivo, que ya no va a existir.
    sobra = r"\s+ok$|^Performing |^-+$|^Failure, exiting|^\s+/\S+\.txt|^\s*$"
    texto = " ".join(x.strip() for x in fallo.salida.splitlines() if not re.search(sobra, x))
    texto = re.sub(
        r"^Checking .*?(?:fatal|failed check:.*?failed:)\s*|A list of .*", "", re.sub(r"\s+", " ", texto)
    )
    if errores := re.findall(r"pg_dump(?:all)?: error: (.*)", fallo.registros):
        texto += " " + errores[0]
    nombres = [
        re.sub(r"^\s+(\(oid=\d+\) )?(\w+: )?", "", x).strip()
        for x in fallo.listas.splitlines()
        if re.match(r"\s+\S", x)
    ]
    nombres += re.findall(
        r'(?:could not load library|slot|subscription:?) "([^"]+)"', fallo.salida + fallo.listas
    )
    # Según la versión, la biblioteca sale con $libdir/ delante o sin él.
    nombres = [n.removeprefix("$libdir/") for n in nombres]
    return Motivo("--check", texto.strip(), list(dict.fromkeys(nombres))), []


_RETIRAR = r"""
with pedidos as (select unnest(%(nombres)s::text[]) as nombre),
rel as (
  select c.oid, c.relkind, n.nspname || '.' || c.relname as nombre, c.oid::regclass as reg,
         case c.relkind when 'm' then 'materialized view' when 'v' then 'view' when 'c' then 'type'
              when 'i' then 'index' when 'f' then 'foreign table' else 'table' end as tipo
  from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.oid >= 16384),
fun as (
  select p.oid, n.nspname || '.' || p.proname as nombre, regexp_replace(p.probin, '^\$libdir/', '') as probin
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace where p.oid >= 16384)
select case when relkind in ('r', 'p') then format('alter table %%s drop column %%I cascade', reg, attname)
            else format('drop %%s if exists %%s cascade', tipo, reg) end, rel.nombre
from rel join pg_attribute a on a.attrelid = rel.oid and not attisdropped
join pedidos p on p.nombre = rel.nombre || '.' || attname
union all
select format('drop %%s if exists %%s cascade', tipo, reg), rel.nombre from rel join pedidos p using (nombre)
union all
select format('alter table %%s drop constraint %%I cascade', k.conrelid::regclass, k.conname),
       format('%%s on %%s', k.conname, k.conrelid::regclass)
from pg_constraint k join rel on rel.oid = k.conindid and k.contype in ('p', 'u', 'x')
join pedidos p on p.nombre = rel.nombre
union all
select format('drop extension if exists %%I cascade', x.extname), x.extname
from pg_extension x where exists (
  select 1 from pg_depend d join fun on fun.oid = d.objid join pedidos p on p.nombre = fun.probin
  where d.refclassid = 'pg_extension'::regclass and d.refobjid = x.oid and d.deptype = 'e')
union all
select format('drop routine if exists %%s cascade', fun.oid::regprocedure), fun.nombre
from fun join pedidos p on p.nombre = fun.probin or split_part(p.nombre, '(', 1) = fun.nombre
where not exists (select 1 from pg_depend d where d.objid = fun.oid and d.deptype = 'e')
union all
select format('drop operator if exists %%s cascade', i.identity), n.nspname || '.' || o.oprname
from pg_operator o join pg_namespace n on n.oid = o.oprnamespace
cross join lateral pg_identify_object('pg_operator'::regclass, o.oid, 0) i
join pedidos p on split_part(p.nombre, ' (', 1) = n.nspname || '.' || o.oprname
where o.oid >= 16384
union all
select format('drop conversion if exists %%I.%%I cascade', n.nspname, c.conname),
       n.nspname || '.' || c.conname
from pg_conversion c join pg_namespace n on n.oid = c.connamespace
join pedidos p on p.nombre = n.nspname || '.' || c.conname where c.oid >= 16384
union all
select format('drop subscription if exists %%I', s.subname), s.subname
from pg_subscription s join pedidos p on p.nombre like '%%' || s.subname || '%%'
union all
select case when s.setrole = 0 then format('alter database %%I reset %%s', d.datname, p.nombre)
            else format('alter role %%I %%s reset %%s', r.rolname,
                        'in database ' || quote_ident(d.datname), p.nombre) end,
       coalesce(r.rolname, d.datname)
from pg_db_role_setting s left join pg_database d on d.oid = s.setdatabase
left join pg_roles r on r.oid = s.setrole
join pedidos p on exists (select 1 from unnest(s.setconfig) x where split_part(x, '=', 1) = p.nombre)
"""


def _retirar(cont: Contenedor, motivo: Motivo, errores: list[ErrorCarga]) -> bool:
    """Quita de la copia lo que impide seguir y añade los objetos al motivo. Falso si no hay nada."""
    quitados = 0
    cont.arrancar("copia", False)
    try:
        with cont.conectar(False) as con:
            con.autocommit = True
            ordenes = list(con.execute(_RETIRAR, {"nombres": motivo.objetos}).fetchall())
            if "prepared transaction" in motivo.texto:
                filas = con.execute("select gid from pg_prepared_xacts where database = current_database()")
                ordenes += [(f"rollback prepared '{g}'", g) for (g,) in filas.fetchall()]
            if "slot" in motivo.texto:
                filas = con.execute("select slot_name from pg_replication_slots where not active")
                ordenes += [(f"select pg_drop_replication_slot('{s}')", s) for (s,) in filas.fetchall()]
            quitar = [(o, [n]) for o, n in ordenes]
            for e in errores:
                tipo, identidad = _identificar(con, e)
                if tipo:
                    orden = f"drop {tipo} if exists {identidad} cascade"
                    if tipo == "table constraint":
                        restriccion, tabla = identidad.rsplit(" on ", 1)
                        orden = f"alter table {tabla} drop constraint {restriccion} cascade"
                    quitar.append((orden, []))
                    if e.error == motivo.texto:
                        e.objeto = identidad
            for orden, nombres in quitar:
                ordenes = [orden]
                if m := re.match(r"alter table (.+) drop column", orden):
                    ordenes.append(
                        f"drop table if exists {m[1]} cascade"
                    )  # las columnas heredadas no se quitan
                for alternativa in ordenes:
                    try:
                        con.execute(alternativa)
                    except psycopg.Error:
                        continue  # ya cayó en cascada, o es de un tipo que no se puede quitar suelto
                    quitados += 1
                    motivo.objetos += nombres
                    break
            motivo.objetos += [e.objeto for e in errores if e.objeto and e.error == motivo.texto]
    finally:
        cont.parar("copia")
    motivo.objetos = list(dict.fromkeys(motivo.objetos))
    return quitados > 0


def _seguros(errores: list[ErrorCarga]) -> list[ErrorCarga]:
    """Errores de la restauración que también pararían pg_upgrade: definiciones, no datos ni consecuencias."""
    tipos = (
        r"(VIEW|MATERIALIZED VIEW|FUNCTION|PROCEDURE|AGGREGATE|OPERATOR|TYPE|DOMAIN|TABLE|RULE|TRIGGER|CAST) "
    )
    propios = [e for e in errores if e.clase and re.match(tipos, e.tipo) and not e.previo]
    return [e for e in propios if not any(o is not e and nombra(e.error, o.objeto) for o in propios)]


def enumerar_motivos(cont: Contenedor, fallo: Fallo, errores: list[ErrorCarga]) -> tuple[list[Motivo], bool]:
    """pg_upgrade se para en el primer problema. Lo quita de una copia y repite, para conocerlos todos."""
    _exigir(cont.sh("cp -a viejo copia"), "No se pudo copiar el clúster")
    motivos: list[Motivo] = []
    pendientes = _seguros(errores)
    for _ in range(MAX_VUELTAS):
        motivo, propios = _explicar(fallo)
        motivos.append(motivo)
        if propios and pendientes:
            # Los demás objetos que no se pueden crear pararían las vueltas siguientes, uno a uno.
            vistos = {(e.clase, e.oid) for e in propios}
            ya = [o for m in motivos for o in m.objetos]
            otros = [
                e
                for e in pendientes
                if (e.clase, e.oid) not in vistos and not any(nombra(o, e.objeto) for o in ya)
            ]
            motivos += [Motivo("restauración", e.error, [e.objeto]) for e in otros]
            propios, pendientes = propios + otros, []
        if not _retirar(cont, motivo, propios):
            return motivos, False
        cont.crear("nuevo_copia", True)
        fallo = _pg_upgrade(cont, "copia", "nuevo_copia")
        if not fallo:
            return motivos, True
    return motivos, False


# --- Cruce de resultados ---


def esperado(c: Caso, a: int) -> str:
    return c.clase if c.clase != "sano" and c.desde is not None and c.desde <= a else "sano"


def decidir(
    casos: list[Caso], motivos: list[Motivo], globales: list[str], errores: list[ErrorCarga], a: int
) -> None:
    """Anota en cada caso lo que ha pasado de verdad."""
    for c in casos:
        c.comparacion = comparar(c.antes, c.despues)
        c.bloqueos = [m.texto for m in motivos if any(nombra(o, c.objeto) for o in m.objetos)]
        c.errores_restaurar = [e.error for e in errores if not e.previo and nombra(e.objeto, c.objeto)]
        c.errores_restaurar += [g for g in globales if nombra(g, c.objeto)]
    # Motivos que no nombran ningún caso, como las transacciones preparadas: solo se atribuyen si no hay duda.
    sueltos = [m for m in motivos if not any(nombra(o, c.objeto) for o in m.objetos for c in casos)]
    huerfanos = [c for c in casos if c.bloquea_upgrade and _debe_bloquear(c, a) and not c.bloqueos]
    if len(sueltos) == len(huerfanos) == 1:
        huerfanos[0].bloqueos = [f"{sueltos[0].texto} (atribuido por descarte)"]
    for c in casos:
        if c.bloqueos:
            c.real = "bloquea"
        elif c.comparacion == "error" or c.errores_restaurar:
            c.real = "rompe"
        elif c.comparacion == "distinto":
            c.real = "cambia"
        else:
            c.real = "igual" if c.comparacion == "igual" else "sin comprobar"


def _debe_bloquear(c: Caso, a: int) -> bool:
    return c.bloquea_upgrade and (c.desde is None or c.desde <= a)


def cruzar(casos: list[Caso], hallazgos: list[dict], a: int) -> dict:
    for c in casos:
        c.hallazgos = [h for h in hallazgos if nombra(h["lugar"], c.objeto)]
    con_cambio = [c for c in casos if c.real in ("bloquea", "rompe", "cambia")]
    objetos_con_cambio = {c.objeto for c in con_cambio}
    desacuerdos = []
    for c in casos:
        debe = esperado(c, a)
        if debe != "sano" and c.real == "igual":
            desacuerdos.append((c, f"dice «{debe}» desde la {c.desde}, pero el resultado es idéntico"))
        if debe == "sano" and c in con_cambio and not _debe_bloquear(c, a):
            desacuerdos.append((c, f"no debía cambiar en la {a}, pero la subida real da «{c.real}»"))
        if _debe_bloquear(c, a) and not c.bloqueos:
            desacuerdos.append((c, "dice que bloquea pg_upgrade, pero no lo ha bloqueado"))
        if c.bloqueos and not _debe_bloquear(c, a) and debe != "sano":
            desacuerdos.append((c, "bloquea pg_upgrade y la etiqueta no lo dice"))
        if c.antes and "sqlstate" in c.antes and c.real == "igual":
            desacuerdos.append(
                (c, f"ya fallaba igual antes de subir ({c.antes['sqlstate']} {c.antes['error']})")
            )
    return {
        "detectados": [c for c in con_cambio if c.hallazgos],
        "perdidos": [c for c in con_cambio if not c.hallazgos],
        "falsas_alarmas": [
            c for c in casos
            if esperado(c, a) == "sano" and c.real == "igual" and c.objeto not in objetos_con_cambio
            and any(h["gravedad"] in ("alta", "media") for h in c.hallazgos)
        ],
        "sin_comprobar": [c for c in casos if c.real == "sin comprobar"],
        "desacuerdos": desacuerdos,
        "hallazgos_sin_caso": [h for h in hallazgos if not any(h in c.hallazgos for c in casos)],
    }  # fmt: skip


# --- Salida ---


def _corto(texto: str, ancho: int) -> str:
    texto = re.sub(r"\s+", " ", texto)
    return texto if len(texto) <= ancho else texto[: ancho - 3] + "..."


def _dicho(r: dict | None) -> str:
    if r is None:
        return "-"
    return f"{r['sqlstate']} {r['error']}" if "sqlstate" in r else str(r["valor"])


def imprimir(o, casos: list[Caso], motivos: list[Motivo], completa: bool, globales: list[str],
             errores: list[ErrorCarga], cruce: dict) -> None:  # fmt: skip
    print(f"\nPostgreSQL {o.de} a {o.a}")
    if not motivos:
        print("pg_upgrade: correcto. Los casos se han repetido en el clúster actualizado.")
    else:
        print(
            "pg_upgrade: NO termina. Los casos se han repetido "
            + ("sin los objetos que lo impiden y, los de esos objetos," if completa else "solo")
            + " tras un volcado y restauración."
        )
        for m in motivos:
            print(
                f"  [{m.fase}] {_corto(m.texto, 160)}"
                + (f"\n      {', '.join(m.objetos[:8])}" if m.objetos else "")
            )
        print(
            "  Sin esos objetos, pg_upgrade termina bien."
            if completa
            else "  Puede haber más: no se ha podido seguir."
        )
    for e in globales:
        print(f"  roles y parámetros: {_corto(e, 140)}")
    for e in errores:
        print(
            f"  al restaurar {_corto(e.objeto, 50)}: {_corto(e.error, 100)}"
            + (" (ya fallaba)" if e.previo else "")
        )

    ancho_id = max([len(c.id) for c in casos] + [4])
    ancho_ob = min(max([len(c.objeto) for c in casos] + [6]), 40)
    print(f"\n{'CASO':{ancho_id}}  {'OBJETO':{ancho_ob}}  {'ETIQUETA':12}  {'REAL':13}  PGSALTO")
    for c in casos:
        etiqueta = c.clase + (f" ({c.desde})" if c.desde else "")
        reglas = ", ".join(dict.fromkeys(f"{h['regla']} {h['gravedad']}" for h in c.hallazgos)) or "-"
        objeto = _corto(c.objeto, ancho_ob)
        print(f"{c.id:{ancho_id}}  {objeto:{ancho_ob}}  {etiqueta:12}  {c.real:13}  {reglas}")

    print(f"\nPerdidos, cambian de verdad y pgsalto calla: {len(cruce['perdidos'])}")
    for c in cruce["perdidos"]:
        causa = (c.bloqueos or c.errores_restaurar or [f"{_dicho(c.antes)} -> {_dicho(c.despues)}"])[0]
        print(f"  {c.id}: {_corto(causa, 170)}")
    print(f"Falsas alarmas, sanos con hallazgo alto o medio: {len(cruce['falsas_alarmas'])}")
    for c in cruce["falsas_alarmas"]:
        print(f"  {c.id}: {', '.join(dict.fromkeys(h['regla'] for h in c.hallazgos))}")
    print(f"Desacuerdos entre casos.yaml y la realidad: {len(cruce['desacuerdos'])}")
    for c, porque in cruce["desacuerdos"]:
        print(f"  {c.id}: {porque}")
    if cruce["sin_comprobar"]:
        print("Sin comprobar: " + ", ".join(f"{c.id} ({c.comparacion})" for c in cruce["sin_comprobar"]))
    print(f"Hallazgos sin caso: {len(cruce['hallazgos_sin_caso'])}")
    for h in cruce["hallazgos_sin_caso"]:
        print(f"  {h['gravedad']:5}  {h['regla']}  {_corto(h['lugar'], 80)}")
    total = len(cruce["detectados"]) + len(cruce["perdidos"])
    print(f"\nDetectados {len(cruce['detectados'])} de {total} cambios reales.")


def a_json(o, casos, motivos, completa, globales, errores, cruce, informe) -> str:
    ids = {k: [c.id for c in cruce[k]] for k in ("detectados", "perdidos", "falsas_alarmas", "sin_comprobar")}
    return json.dumps(
        {
            "de": o.de,
            "a": o.a,
            "pg_upgrade": {
                "correcto": not motivos,
                "motivos": [asdict(m) for m in motivos],
                "lista_completa": completa,
            },
            "errores_globales": globales,
            "errores_restaurar": [asdict(e) for e in errores],
            **ids,
            "desacuerdos": [{"id": c.id, "motivo": m} for c, m in cruce["desacuerdos"]],
            "hallazgos_sin_caso": cruce["hallazgos_sin_caso"],
            "casos": [asdict(c) | {"esperado": esperado(c, o.a)} for c in casos],
            "pgsalto": {k: informe[k] for k in ("no_comprobadas", "descartadas", "revision_manual")},
        },
        ensure_ascii=False,
        indent=2,
    )


def banco(o) -> None:
    carpeta = Path(o.laboratorio) / f"v{o.de}"
    casos = leer_casos(carpeta / "casos.yaml")
    sql = (carpeta / "bd.sql").read_bytes().replace(b"\r\n", b"\n")
    motivos, completa, globales, errores = [], True, [], []
    with Contenedor(o.de, o.a) as cont:
        print(f"Creando la base en PostgreSQL {o.de}...")
        cont.crear("viejo", False)
        cont.arrancar("viejo", False)
        _exigir(cont.sh(f"$V/createdb -p 5432 {BASE}"), "No se pudo crear la base")
        _exigir(
            cont.sh(f"$V/psql -X -q -p 5432 -d {BASE} -v ON_ERROR_STOP=1 -f - >/dev/null", sql),
            "Falla bd.sql",
        )
        with cont.conectar(False) as con:
            cont.checksums = con.execute("show data_checksums").fetchone()[0] == "on"
        print("Ejecutando los casos y pgsalto...")
        antes, otra_vez = (ejecutar_casos(cont, casos, False) for _ in range(2))
        for c in casos:
            c.antes = antes.get(c.id)
            if c.antes and _firma(c.antes) != _firma(otra_vez[c.id]):
                c.antes["inestable"] = True  # cambia en cada ejecución: no sirve para comparar
        informe = analizar(cont)

        print(f"Subiendo a PostgreSQL {o.a} con pg_upgrade...")
        cont.parar("viejo")
        cont.crear("nuevo", True)
        fallo = _pg_upgrade(cont, "viejo", "nuevo", "--check") or _pg_upgrade(cont, "viejo", "nuevo")
        if not fallo:
            cont.arrancar("nuevo", True)
        else:
            print("pg_upgrade no ha terminado. Volcando y restaurando, y buscando todos los motivos...")
            globales, errores = volcar_y_restaurar(cont)
            motivos, completa = enumerar_motivos(cont, fallo, errores)
        repetir_casos(cont, casos, bool(motivos), completa)

    decidir(casos, motivos, globales, errores, o.a)
    cruce = cruzar(casos, informe["hallazgos"], o.a)
    imprimir(o, casos, motivos, completa, globales, errores, cruce)
    if o.json:
        texto = a_json(o, casos, motivos, completa, globales, errores, cruce, informe)
        Path(o.json).write_text(texto, encoding="utf-8")
        print(f"Informe: {o.json}")


def main() -> int:
    for salida in (sys.stdout, sys.stderr):
        if hasattr(salida, "reconfigure"):
            salida.reconfigure(encoding="utf-8", line_buffering=True)
    p = argparse.ArgumentParser(
        description="Sube una base de prueba con pg_upgrade y lo compara con pgsalto."
    )
    p.add_argument("--de", type=int, required=True, help="versión antigua")
    p.add_argument("--a", type=int, required=True, help="versión nueva")
    p.add_argument("--json", help="archivo donde guardar el detalle")
    p.add_argument("--laboratorio", default=str(AQUI), help="carpeta con vNN/bd.sql y vNN/casos.yaml")
    o = p.parse_args()
    if o.de >= o.a:
        p.error("--a debe ser mayor que --de")
    try:
        banco(o)
    except (ErrorBanco, psycopg.Error, OSError, yaml.YAMLError, subprocess.SubprocessError) as e:
        print(f"Error del banco: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
