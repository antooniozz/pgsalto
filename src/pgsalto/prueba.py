"""Prueba real: copia el esquema (sin datos) a un PostgreSQL de la versión de destino en Docker."""

from __future__ import annotations

import os
import re
import subprocess
import time
import uuid
from dataclasses import dataclass, field

import psycopg
from psycopg.conninfo import conninfo_to_dict

from .modelos import ErrorPgsalto

_LOCALES = {"localhost", "127.0.0.1", "::1", ""}


@dataclass
class ResultadoPrueba:
    errores_carga: list[str] = field(default_factory=list)
    errores_funciones: list[tuple[str, str]] = field(default_factory=list)
    funciones: int = 0
    plpgsql_check: bool = False


def _docker(*args: str, entrada: str | None = None, entorno: dict | None = None) -> subprocess.CompletedProcess:


    try:
        return subprocess.run(
            ["docker", *args], check=False, input=entrada, capture_output=True, text=True, encoding="utf-8", errors="replace",
            env={**os.environ, **(entorno or {})}, timeout=600,
        )  # fmt: skip
    except FileNotFoundError as e:
        raise ErrorPgsalto("Hace falta Docker para la prueba real.") from e


def _exigir(p: subprocess.CompletedProcess, que: str) -> str:
    if p.returncode:
        raise ErrorPgsalto(f"{que}: {(p.stderr or p.stdout).strip()[-600:]}")
    return p.stdout


def _errores(stderr: str) -> list[str]:
    return [re.sub(r"^psql:\S*?:?\d*:?\s*", "", x) for x in stderr.splitlines() if "ERROR:" in x]


def probar(dsn: str, a: int, imagen: str | None = None, decir=print) -> ResultadoPrueba:
    d = conninfo_to_dict(dsn)
    with psycopg.connect(dsn, connect_timeout=10) as con:
        origen = con.info
        base, usuario, puerto = origen.dbname, origen.user, str(origen.port)
        host = "host.docker.internal" if (d.get("host") or "") in _LOCALES else d["host"]
        clave = origen.password or ""
        roles = [r[0] for r in con.execute("select rolname from pg_roles where oid >= 16384")]

    imagen = imagen or f"postgres:{a}"
    nombre = f"pgsalto-prueba-{uuid.uuid4().hex[:8]}"
    res = ResultadoPrueba()
    decir(f"Arrancando {imagen}...")
    _exigir(
        _docker("run", "-d", "--rm", "--name", nombre, "--add-host", "host.docker.internal:host-gateway",
                "-e", "POSTGRES_HOST_AUTH_METHOD=trust", "--network", "bridge", imagen),
        "No se pudo arrancar el contenedor",
    )  # fmt: skip
    try:
        for _ in range(60):
            # Por TCP: el servidor temporal de la inicialización solo escucha en el socket local.
            if _docker("exec", nombre, "pg_isready", "-h", "127.0.0.1", "-U", "postgres").returncode == 0:
                break
            time.sleep(1)
        else:
            raise ErrorPgsalto("El PostgreSQL de destino no ha arrancado a tiempo.")

        decir("Copiando el esquema, sin datos...")
        volcado = _exigir(
            _docker("exec", "-e", "PGPASSWORD", nombre, "pg_dump", "-h", host, "-p", puerto, "-U", usuario,
                    "--schema-only", "--no-owner", "--no-privileges", "--no-publications", "--no-subscriptions", base,
                    entorno={"PGPASSWORD": clave}),
            "No se pudo volcar el esquema",
        )  # fmt: skip

        def psql(sql: str, *extra: str):
            return _docker("exec", "-i", nombre, "psql", "-X", "-q", "-U", "postgres", *extra, entrada=sql)

        psql("create database prueba;")
        psql("".join('create role "{}";\n'.format(r.replace('"', '""')) for r in roles))
        res.errores_carga = _errores(psql(volcado, "-d", "prueba").stderr)

        decir("Comprobando las funciones...")
        filas = psql(
            "select p.oid::regprocedure from pg_proc p join pg_language l on l.oid = p.prolang "
            "where p.oid >= 16384 and l.lanname in ('sql', 'plpgsql') and not exists "
            "(select 1 from pg_depend e where e.objid = p.oid and e.deptype = 'e');",
            "-d", "prueba", "-At",
        ).stdout.splitlines()  # fmt: skip
        res.funciones = len(filas)
        # Volver a crear cada función con check_function_bodies obliga a revisar su sintaxis.
        for f in filas:
            literal = f.replace("'", "''")
            p = psql(
                "set check_function_bodies = on;\n"
                f"select pg_get_functiondef('{literal}'::regprocedure) \\gexec\n",
                "-d", "prueba",
            )  # fmt: skip
            res.errores_funciones += [(f, e) for e in _errores(p.stderr)]

        instalado = _docker("exec", "-u", "root", nombre, "sh", "-c",
                            f"apt-get update -qq && apt-get install -y -qq postgresql-{a}-plpgsql-check")  # fmt: skip
        if instalado.returncode == 0:
            creada = psql("create extension plpgsql_check;", "-d", "prueba", "-v", "ON_ERROR_STOP=1")
            res.plpgsql_check = creada.returncode == 0
        if res.plpgsql_check:
            salida = psql(
                r"""
                select p.oid::regprocedure || E'\t' || c.message || coalesce(' (línea ' || c.lineno || ' del cuerpo)', '')
                from pg_proc p join pg_language l on l.oid = p.prolang
                left join (select distinct on (tgfoid) tgfoid, tgrelid from pg_trigger where not tgisinternal) t
                  on t.tgfoid = p.oid
                cross join lateral plpgsql_check_function_tb(p.oid, coalesce(t.tgrelid, 0)) c
                where l.lanname = 'plpgsql' and p.oid >= 16384 and c.level = 'error'
                  and (p.prorettype <> 'trigger'::regtype or t.tgrelid is not null)
                  and not exists (select 1 from pg_depend e where e.objid = p.oid and e.deptype = 'e');
                """,
                "-d", "prueba", "-At", "-v", "ON_ERROR_STOP=1",
            )  # fmt: skip
            if salida.returncode:
                res.plpgsql_check = False
            ya = {f for f, _ in res.errores_funciones}
            nuevos = [tuple(x.split("\t", 1)) for x in salida.stdout.splitlines() if "\t" in x]
            res.errores_funciones += [(f, e) for f, e in nuevos if f not in ya]
        return res
    finally:
        _docker("rm", "-f", nombre)
