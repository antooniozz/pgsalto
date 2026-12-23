"""Lee los objetos de una base de datos. Nunca escribe: la sesión se abre en solo lectura."""

from __future__ import annotations

import getpass
import os
import sys

import psycopg

from .modelos import Consulta, ErrorPgsalto, Fuente

# Sin este search_path, quien pueda crear funciones en una base lograría que las ejecutara pgsalto, que
# muchas veces entra como superusuario: PostgreSQL prefiere una función propia si encajan mejor los tipos.
BUSQUEDA_SEGURA = "-c search_path=pg_catalog,pg_temp"
_SESION = f"{BUSQUEDA_SEGURA} -c default_transaction_read_only=on -c statement_timeout=60000 -c lock_timeout=5000"

_PROPIOS = """
  n.nspname not in ('pg_catalog', 'information_schema') and n.nspname not like 'pg\\_%%'
  and not exists (select 1 from pg_depend e where e.objid = {oid} and e.deptype = 'e')
"""

_FUNCIONES = f"""
select case p.prokind when 'p' then 'procedimiento ' else 'función ' end
       || format('%%I.%%I(%%s)', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid)),
       l.lanname, case when l.lanname in ('sql', 'plpgsql') then pg_get_functiondef(p.oid) else p.prosrc end
from pg_proc p join pg_namespace n on n.oid = p.pronamespace join pg_language l on l.oid = p.prolang
where p.prokind in ('f', 'p', 'w') and l.lanname not in ('c', 'internal') and {_PROPIOS.format(oid="p.oid")}
order by 1
"""

_OTROS = f"""
select case c.relkind when 'm' then 'vista materializada ' else 'vista ' end || format('%%I.%%I', n.nspname, c.relname),
       'sql', pg_get_viewdef(c.oid)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('v', 'm') and {_PROPIOS.format(oid="c.oid")}
union all
select 'trigger ' || format('%%I en %%I.%%I', t.tgname, n.nspname, c.relname), 'sql', pg_get_triggerdef(t.oid)
from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
where not t.tgisinternal and {_PROPIOS.format(oid="c.oid")}
union all
select 'índice ' || format('%%I.%%I', n.nspname, c.relname), 'sql', pg_get_indexdef(c.oid)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('i', 'I') and {_PROPIOS.format(oid="c.oid")}
union all
select 'restricción ' || format('%%I en %%I.%%I', k.conname, n.nspname, c.relname), 'sql', pg_get_constraintdef(k.oid)
from pg_constraint k join pg_class c on c.oid = k.conrelid join pg_namespace n on n.oid = c.relnamespace
where k.contype in ('c', 'x') and {_PROPIOS.format(oid="c.oid")}
union all
select 'valor por defecto de ' || format('%%I.%%I.%%I', n.nspname, c.relname, a.attname), 'sql',
       pg_get_expr(d.adbin, d.adrelid)
from pg_attrdef d join pg_class c on c.oid = d.adrelid join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
where {_PROPIOS.format(oid="c.oid")}
union all
select 'regla ' || format('%%I en %%I.%%I', r.rulename, n.nspname, c.relname), 'sql', pg_get_ruledef(r.oid)
from pg_rewrite r join pg_class c on c.oid = r.ev_class join pg_namespace n on n.oid = c.relnamespace
where r.rulename <> '_RETURN' and {_PROPIOS.format(oid="c.oid")}
order by 1
"""

_DEPENDIENTES = """
with recursive usa as (
  select distinct r.ev_class as vista, d.refobjid as base from pg_rewrite r
  join pg_depend d on d.classid = 'pg_rewrite'::regclass and d.objid = r.oid and d.refclassid = 'pg_class'::regclass
  where r.rulename = '_RETURN' and d.refobjid <> r.ev_class
), todas as (select vista, base from usa union select t.vista, u.base from todas t join usa u on u.vista = t.base),
nombres as (
  select c.oid, case c.relkind when 'm' then 'vista materializada ' else 'vista ' end
         || format('%%I.%%I', n.nspname, c.relname) as lugar
  from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('v', 'm')
)
select v.lugar, b.lugar from todas t join nombres v on v.oid = t.vista join nombres b on b.oid = t.base order by 1, 2
"""

_CONFIGURACION = """
select ruta, pg_read_binary_file(ruta, 0, 2000000, true) from (
  select current_setting('config_file') as ruta union select current_setting('hba_file')
  union select sourcefile from pg_file_settings
) f where ruta <> '' order by 1
"""

_LENGUAJES = {"sql": "sql", "plpgsql": "sql", "plv8": "js"}


class BaseDatos:
    def __init__(self, dsn: str = "", **parametros):
        try:
            self.con = psycopg.connect(
                dsn,
                autocommit=True,
                connect_timeout=10,
                options=_SESION,
                application_name="pgsalto",
                client_encoding="utf8",
                **parametros,
            )
        except psycopg.Error as e:
            aviso = ""
            if "unsupported startup parameter" in str(e):
                aviso = "\nConecta directamente con PostgreSQL, no a través de PgBouncer."
            raise ErrorPgsalto(f"No se pudo conectar a la base de datos: {e}{aviso}") from e
        self.version = self.con.info.server_version // 10000

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.con.close()

    def _leer(self, sql: str, params: dict | None = None) -> list[tuple]:
        try:
            return self.con.execute(sql, params).fetchall()
        except psycopg.errors.CharacterNotInRepertoire:
            # Una base SQL_ASCII puede guardar textos que no son UTF-8. Leídos como LATIN1 no fallan nunca.
            if self.con.info.parameter_status("server_encoding") != "SQL_ASCII":
                raise
            self.con.execute("set client_encoding = 'LATIN1'")
            return self.con.execute(sql, params).fetchall()

    def objetos(self) -> list[Fuente]:
        # Pasar un diccionario hace que psycopg trate %% igual en todas las consultas.
        filas = self._leer(_FUNCIONES, {}) + self._leer(_OTROS, {})
        return [
            Fuente("bd", lugar, "python" if leng.startswith("plpython") else _LENGUAJES.get(leng, "otro"), texto)
            for lugar, leng, texto in filas
            if texto
        ]

    def vistas_dependientes(self) -> list[tuple[str, str]]:
        """Pares (vista, vista de la que depende), también a través de otras."""
        return self._leer(_DEPENDIENTES, {})

    def configuracion(self) -> list[Fuente]:
        """postgresql.conf, los archivos que incluye y pg_hba.conf. Hace falta ser superusuario."""
        return [
            Fuente("bd", f"archivo {ruta}", "conf", bytes(datos).decode("utf-8", errors="replace"))
            for ruta, datos in self.con.execute(_CONFIGURACION).fetchall()
            if datos
        ]

    def consultar(self, c: Consulta) -> list[tuple]:
        return self._leer(c.sql, c.params)


class Servidor:
    """Un servidor completo. Acepta los datos de psql y respeta PGHOST, PGSERVICE, .pgpass y el socket local."""

    def __init__(self, **parametros):
        self.parametros = {k: v for k, v in parametros.items() if v}
        self.primera = self._entrar()
        info = self.primera.con.info
        self.version = self.primera.version
        local = not info.host or info.host.startswith(("/", "@"))
        self.nombre = f"{os.uname().nodename if local and hasattr(os, 'uname') else info.host}:{info.port}"

    def _entrar(self) -> BaseDatos:
        intentos = [{"dbname": "postgres"}, {"dbname": "template1"}]
        fijado = self.parametros.get("host") or os.environ.get("PGHOST") or os.environ.get("PGSERVICE")
        if not fijado and os.name != "nt":  # cada distribución deja el socket en un sitio
            intentos.append({"dbname": "postgres", "host": "/tmp"})
        error = None
        for intento in intentos:
            try:
                return self._abrir(**intento)
            except ErrorPgsalto as e:
                error = error or e
        raise error

    def _abrir(self, **otros) -> BaseDatos:
        try:
            return BaseDatos(**{**self.parametros, **otros})
        except ErrorPgsalto as e:
            conexion = getattr(e.__cause__, "pgconn", None)
            if not (conexion and conexion.needs_password) or "password" in self.parametros:
                raise
            if not (sys.stdin.isatty() and sys.stderr.isatty()):
                raise ErrorPgsalto("El servidor pide contraseña. Guárdala en .pgpass o usa PGPASSWORD.") from e
            self.parametros["password"] = getpass.getpass("Contraseña: ")
            return BaseDatos(**{**self.parametros, **otros})

    def bases(self) -> list[str]:
        """Todas las que admiten conexiones, también template1: pg_upgrade las revisa todas."""
        return [
            n for (n,) in self.primera.con.execute(
                "select datname from pg_database where datallowconn and datconnlimit <> -2 and datname <> 'template0' "
                "order by datname"
            )
        ]  # fmt: skip

    def abrir(self, base: str) -> BaseDatos:
        return self._abrir(dbname=base)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.primera.con.close()
