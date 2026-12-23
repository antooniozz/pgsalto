from __future__ import annotations

import argparse
import os
import sys
from collections import Counter
from pathlib import Path

import psycopg

from . import catalogo, informe
from .base_datos import BaseDatos
from .codigo import leer
from .modelos import GRAVEDADES, ErrorPgsalto
from .motor import analizar
from .prueba import probar
from .seguimiento import ESTADOS, Seguimiento


def _argumentos() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="pgsalto", description="Revisa qué se rompe al subir de versión de PostgreSQL.")
    sub = p.add_subparsers(dest="orden", required=True)
    bd = os.environ.get("PGSALTO_BD")
    seg = os.environ.get("PGSALTO_SEGUIMIENTO")

    x = sub.add_parser("analizar", help="analiza una base de datos, una carpeta de código o ambas")
    x.add_argument("--bd", default=bd, help="conexión a la base que quieres subir (o variable PGSALTO_BD)")
    x.add_argument("--codigo", help="carpeta del proyecto")
    x.add_argument("--de", type=int, help="versión actual; si das --bd, se detecta sola")
    x.add_argument("--a", type=int, required=True, help="versión de destino")
    x.add_argument("--proyecto", help="nombre para el informe y el seguimiento")
    x.add_argument("--seguimiento", default=seg, help="conexión donde guardar el progreso (o PGSALTO_SEGUIMIENTO)")
    x.add_argument("--html", help="archivo del informe HTML")
    x.add_argument("--json", help="archivo del informe JSON")
    x.add_argument("--fallar-en", choices=GRAVEDADES, help="devuelve 1 si queda algo pendiente de esta gravedad o más")

    x = sub.add_parser("cambios", help="lista los cambios entre dos versiones")
    x.add_argument("--de", type=int, required=True)
    x.add_argument("--a", type=int, required=True)

    x = sub.add_parser("estado", help="enseña lo que falta por corregir")
    x.add_argument("--proyecto", required=True)
    x.add_argument("--seguimiento", default=seg)

    x = sub.add_parser("marcar", help="cambia el estado de un hallazgo")
    x.add_argument("huella")
    x.add_argument("estado", choices=ESTADOS)
    x.add_argument("--nota", default="")
    x.add_argument("--proyecto", required=True)
    x.add_argument("--seguimiento", default=seg)

    x = sub.add_parser("probar", help="carga el esquema en la versión de destino con Docker")
    x.add_argument("--bd", default=bd)
    x.add_argument("--a", type=int, required=True)
    x.add_argument("--imagen", help="imagen de Docker; por defecto, postgres:VERSION")
    return p


def _analizar(o) -> int:
    if not o.bd and not o.codigo:
        raise ErrorPgsalto("Indica --bd, --codigo o ambos.")
    no_leidos: dict[str, str] = {}
    bd = BaseDatos(o.bd) if o.bd else None
    try:
        de = o.de or (bd and bd.version)
        if not de:
            raise ErrorPgsalto("Indica la versión actual con --de.")
        if bd and de != bd.version:
            raise ErrorPgsalto(f"Has indicado --de {de}, pero el servidor es PostgreSQL {bd.version}.")
        reglas = catalogo.para_salto(catalogo.cargar(), de, o.a)
        res = analizar(reglas, de, o.a, leer(o.codigo, no_leidos) if o.codigo else None, bd)
    finally:
        if bd:
            bd.con.close()
    res.no_leidos = no_leidos
    res.no_comprobadas += [(None, f"{lugar}: no se ha leído ({motivo})") for lugar, motivo in no_leidos.items()]

    nombre = o.proyecto or (Path(o.codigo).resolve().name if o.codigo else "Base de datos")
    if o.seguimiento:
        with Seguimiento(o.seguimiento) as s:
            c = s.guardar(nombre, res)
        print(f"Seguimiento: {c['nuevos']} nuevos, {c['corregidos']} corregidos, {c['reabiertos']} reabiertos.\n")

    abiertos = [h for h in res.hallazgos if h.estado == "pendiente"]
    for h in abiertos:
        linea = f":{h.linea}" if h.linea else ""
        print(f"{h.regla.gravedad.upper():5}  {h.lugar}{linea}\n       {h.regla.titulo}  [{h.regla.id}, {h.huella}]")
    cuenta = Counter(h.regla.gravedad for h in abiertos)
    print(f"\nPostgreSQL {res.de} a {res.a}: " + ", ".join(f"{cuenta[g]} {g}" for g in GRAVEDADES) + ".")
    print(f"{len(res.manuales)} cambios necesitan revisión manual y {len(res.no_comprobadas)} no se han podido comprobar.")
    for destino, generar in ((o.html, informe.html), (o.json, informe.a_json)):
        if destino:
            Path(destino).write_text(generar(res, nombre), encoding="utf-8")
            print(f"Informe: {destino}")
    limite = GRAVEDADES.index(o.fallar_en) if o.fallar_en else -1
    return int(any(GRAVEDADES.index(h.regla.gravedad) <= limite for h in abiertos))


def _cambios(o) -> int:
    for r in catalogo.para_salto(catalogo.cargar(), o.de, o.a):
        print(f"{r.version}  {'automática' if r.automatica else 'manual    '}  {r.gravedad:5}  {r.titulo}")
    return 0


def _estado(o) -> int:
    with Seguimiento(o.seguimiento) as s:
        cuenta, pendientes = s.progreso(o.proyecto)
    for huella, gravedad, regla, lugar, linea in pendientes:
        print(f"{huella}  {gravedad:5}  {regla}  {lugar}{f':{linea}' if linea else ''}")
    total = sum(cuenta.values())
    print(f"\n{total - cuenta['pendiente']} de {total} resueltos: " + ", ".join(
        f"{n} {e.replace('_', ' ')}" for e, n in cuenta.items()) + ".")  # fmt: skip
    return 0


def _marcar(o) -> int:
    with Seguimiento(o.seguimiento) as s:
        print(f"{s.marcar(o.proyecto, o.huella, o.estado, o.nota)}: {o.estado.replace('_', ' ')}")
    return 0


def _probar(o) -> int:
    if not o.bd:
        raise ErrorPgsalto("Indica --bd o la variable PGSALTO_BD.")
    r = probar(o.bd, o.a, o.imagen)
    print(f"\nErrores al cargar el esquema en PostgreSQL {o.a}: {len(r.errores_carga)}")
    for e in r.errores_carga:
        print(f"  {e}")
    print(f"Errores nuevos en {r.funciones} funciones: {len(r.errores_funciones)}")
    for f, e in r.errores_funciones:
        print(f"  {f}: {e}")
    if r.previos:
        print(f"Ya fallaban en la versión actual: {len({f for f, _ in r.previos})} funciones. No las cuenta la subida.")
    if not r.plpgsql_check:
        print("plpgsql_check no está disponible en estas imágenes: solo se ha comprobado la sintaxis.")
    return int(bool(r.errores_carga or r.errores_funciones))


def main(argv: list[str] | None = None) -> int:
    for salida in (sys.stdout, sys.stderr):
        if hasattr(salida, "reconfigure"):
            salida.reconfigure(encoding="utf-8")
    o = _argumentos().parse_args(argv)
    try:
        if o.orden in ("estado", "marcar") and not o.seguimiento:
            raise ErrorPgsalto("Indica --seguimiento o la variable PGSALTO_SEGUIMIENTO.")
        return {"analizar": _analizar, "cambios": _cambios, "estado": _estado, "marcar": _marcar, "probar": _probar}[
            o.orden
        ](o)
    except (ErrorPgsalto, psycopg.Error, OSError) as e:
        print(f"Error: {e}", file=sys.stderr)
        return 2
