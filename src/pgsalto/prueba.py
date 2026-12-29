"""Prueba real: carga el esquema (sin datos) en la versión actual y en la de destino, con Docker.

Compara las dos para separar lo que rompe la subida de lo que ya fallaba antes.
"""

from __future__ import annotations

import os
import re
import subprocess
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

import psycopg
from psycopg.conninfo import conninfo_to_dict

from .base_datos import BUSQUEDA_SEGURA
from .modelos import ErrorPgsalto

_LOCALES = {"localhost", "127.0.0.1", "::1", ""}


def _docker(*args: str, entrada: str | None = None, entorno: dict | None = None) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(
            ["docker", *args], check=False, input=entrada, capture_output=True, text=True, encoding="utf-8", errors="replace",
            env={**os.environ, **(entorno or {})}, timeout=600,
        )  # fmt: skip
    except FileNotFoundError as e:
        raise ErrorPgsalto("Hace falta Docker para la prueba real.") from e
    except subprocess.TimeoutExpired as e:
        raise ErrorPgsalto("Docker no ha respondido en 10 minutos.") from e


def _exigir(p: subprocess.CompletedProcess, que: str) -> str:
    if p.returncode:
        raise ErrorPgsalto(f"{que}: {(p.stderr or p.stdout).strip()[-600:]}")
    return p.stdout


def _errores(stderr: str) -> list[str]:
    return [re.sub(r"^psql:\S*?:?\d*:?\s*", "", x) for x in stderr.splitlines() if "ERROR:" in x]


_PROPIAS = """
  p.oid >= 16384 and l.lanname in ('sql', 'plpgsql') and p.prokind in ('f', 'p')
  and not exists (select 1 from pg_depend e where e.objid = p.oid and e.deptype = 'e')
"""

# Volver a crear cada función con check_function_bodies obliga a PostgreSQL a revisarla.
_RECREAR = f"""
set check_function_bodies = on;
create table public.pgsalto_errores (funcion text, error text);
do $pgsalto$
declare f record;
begin
  for f in select p.oid, p.oid::regprocedure::text as nombre
           from pg_proc p join pg_language l on l.oid = p.prolang where {_PROPIAS} loop
    begin
      execute pg_get_functiondef(f.oid);
    exception when others then
      insert into public.pgsalto_errores values (f.nombre, sqlerrm);
    end;
  end loop;
end $pgsalto$;
"""

_REVISAR = f"""
do $pgsalto$
declare f record;
begin
  for f in select p.oid, p.oid::regprocedure::text as nombre, coalesce(t.tgrelid, 0) as tabla
           from pg_proc p join pg_language l on l.oid = p.prolang
           left join (select distinct on (tgfoid) tgfoid, tgrelid from pg_trigger where not tgisinternal) t
             on t.tgfoid = p.oid
           where {_PROPIAS} and l.lanname = 'plpgsql' and (p.prorettype <> 'trigger'::regtype or t.tgrelid is not null)
             and p.prorettype <> 'event_trigger'::regtype
             and not exists (select 1 from public.pgsalto_errores e where e.funcion = p.oid::regprocedure::text) loop
    begin
      insert into public.pgsalto_errores
      select f.nombre, c.message || coalesce(' (línea ' || c.lineno || ' del cuerpo)', '')
      from plpgsql_check_function_tb(f.oid, f.tabla) c where c.level = 'error';
    exception when others then
      insert into public.pgsalto_errores values (f.nombre, sqlerrm);
    end;
  end loop;
end $pgsalto$;
"""


@dataclass
class ResultadoPrueba:
    """Los errores nuevos aparecen solo en la versión de destino. Los previos, también en la actual."""

    errores_carga: list[str] = field(default_factory=list)
    errores_funciones: list[tuple[str, str]] = field(default_factory=list)
    previos: list[tuple[str, str]] = field(default_factory=list)
    funciones: int = 0
    plpgsql_check: bool = False


class _Servidor:
    def __init__(self, version: int, imagen: str):
        self.version = version
        self.nombre = f"pgsalto-prueba-{version}-{uuid.uuid4().hex[:8]}"
        self.imagen = imagen
        self.carga: list[str] = []
        self.funciones: list[tuple[str, str]] = []
        self.total = 0
        self.con_check = False

    def psql(self, sql: str, base: str = "prueba", *extra: str) -> subprocess.CompletedProcess:
        return _docker("exec", "-i", self.nombre, "psql", "-X", "-q", "-U", "postgres", "-d", base, *extra, entrada=sql)

    def arrancar(self) -> None:
        _exigir(
            _docker("run", "-d", "--rm", "--name", self.nombre, "--add-host", "host.docker.internal:host-gateway",
                    "-e", "POSTGRES_HOST_AUTH_METHOD=trust", self.imagen),
            "No se pudo arrancar el contenedor",
        )  # fmt: skip
        for _ in range(60):
            # Por TCP: el servidor temporal de la inicialización solo escucha en el socket local.
            if _docker("exec", self.nombre, "pg_isready", "-h", "127.0.0.1", "-U", "postgres").returncode == 0:
                return
            time.sleep(1)
        raise ErrorPgsalto(f"{self.imagen} no ha arrancado a tiempo.")

    def comprobar(self, volcado: str, roles: list[str]) -> None:
        self.psql("create database prueba;", "postgres")
        self.psql("".join('create role "{}";\n'.format(r.replace('"', '""')) for r in roles), "postgres")
        self.carga = _errores(self.psql(volcado).stderr)
        _exigir(self.psql(_RECREAR, "prueba", "-v", "ON_ERROR_STOP=1"), "No se pudieron comprobar las funciones")
        paquete = f"postgresql-{self.version}-plpgsql-check"
        orden = f"apt-get update -qq && apt-get install -y -qq {paquete}"
        if _docker("exec", "-u", "root", self.nombre, "sh", "-c", orden).returncode == 0:
            sql = "create extension plpgsql_check;" + _REVISAR
            self.con_check = self.psql(sql, "prueba", "-v", "ON_ERROR_STOP=1").returncode == 0
        contar = f"select count(*) from pg_proc p join pg_language l on l.oid = p.prolang where {_PROPIAS};"
        self.total = int(_exigir(self.psql(contar, "prueba", "-At"), "No se pudieron contar las funciones"))
        filas = self.psql("select distinct funcion, replace(error, E'\\n', ' ') from pgsalto_errores order by 1, 2;",
                          "prueba", "-At", "-F", "\t").stdout.splitlines()  # fmt: skip
        self.funciones = [tuple(x.split("\t", 1)) for x in filas if "\t" in x]


def probar(dsn: str, a: int, imagen: str | None = None, decir=print) -> ResultadoPrueba:
    d = conninfo_to_dict(dsn)
    with psycopg.connect(dsn, connect_timeout=10, options=BUSQUEDA_SEGURA) as con:
        origen = con.info
        de = origen.server_version // 10000
        base, usuario, puerto = origen.dbname, origen.user, str(origen.port)
        host = "host.docker.internal" if (d.get("host") or "") in _LOCALES else d["host"]
        clave = origen.password or ""
        roles = [r[0] for r in con.execute("select rolname from pg_roles where oid >= 16384")]

    viejo, nuevo = _Servidor(de, f"postgres:{de}"), _Servidor(a, imagen or f"postgres:{a}")
    try:
        with ThreadPoolExecutor(2) as hilos:
            decir(f"Arrancando {viejo.imagen} y {nuevo.imagen}...")
            list(hilos.map(_Servidor.arrancar, (viejo, nuevo)))
            decir("Copiando el esquema, sin datos...")
            volcado = _exigir(
                _docker("exec", "-e", "PGPASSWORD", nuevo.nombre, "pg_dump", "-h", host, "-p", puerto, "-U", usuario,
                        "--schema-only", "--no-owner", "--no-privileges", "--no-publications", "--no-subscriptions",
                        base, entorno={"PGPASSWORD": clave}),
                "No se pudo volcar el esquema",
            )  # fmt: skip
            decir("Comprobando las funciones en las dos versiones...")
            list(hilos.map(lambda s: s.comprobar(volcado, roles), (viejo, nuevo)))
    finally:
        _docker("rm", "-f", viejo.nombre, nuevo.nombre)

    ya_cargaba_mal, ya_fallaban = set(viejo.carga), {f for f, _ in viejo.funciones}
    return ResultadoPrueba(
        errores_carga=[e for e in nuevo.carga if e not in ya_cargaba_mal],
        errores_funciones=[(f, e) for f, e in nuevo.funciones if f not in ya_fallaban],
        previos=[(f, e) for f, e in nuevo.funciones if f in ya_fallaban],
        funciones=nuevo.total,
        plpgsql_check=viejo.con_check and nuevo.con_check,
    )
