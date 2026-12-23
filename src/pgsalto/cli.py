from __future__ import annotations

import argparse
import os
import sys
from collections import Counter
from importlib.metadata import version
from itertools import groupby
from pathlib import Path

import psycopg
from psycopg.conninfo import make_conninfo

from . import arreglar, catalogo, informe, plan
from .base_datos import BaseDatos, Servidor
from .codigo import leer
from .modelos import GRAVEDADES, SEPARADOR, ErrorPgsalto, Resultado
from .motor import analizar, analizar_servidor
from .prueba import probar
from .seguimiento import ESTADOS, Seguimiento

SITIOS = 5  # los que se enseñan de cada cambio sin --detalle


def _servidor(x: argparse.ArgumentParser):
    g = x.add_argument_group("servidor, con las mismas opciones que psql")
    g.add_argument("-h", "--host", help="servidor o carpeta del socket (o PGHOST)")
    g.add_argument("-p", "--port", help="puerto (o PGPORT)")
    g.add_argument("-U", "--username", help="usuario (o PGUSER)")
    return g


def _argumentos() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="pgsalto", description="Revisa qué se rompe al subir de versión de PostgreSQL.")
    p.add_argument("--version", action="version", version=f"pgsalto {version('pgsalto')}")
    sub = p.add_subparsers(dest="orden", required=True)
    bd = os.environ.get("PGSALTO_BD")
    seg = os.environ.get("PGSALTO_SEGUIMIENTO")

    x = sub.add_parser(
        "analizar",
        add_help=False,  # -h es el servidor, como en psql
        help="analiza un servidor completo, una base de datos o una carpeta de código",
        description="Sin opciones, analiza todas las bases del servidor local hasta la última versión conocida.",
    )
    g = _servidor(x)
    g.add_argument("-d", "--dbname", action="append", help="solo esta base; se puede repetir. Por defecto, todas")
    g = x.add_argument_group("qué analizar")
    g.add_argument("--a", type=int, help="versión de destino; por defecto, la última")
    g.add_argument("--bd", default=bd, help="una sola base, como dirección de conexión (o PGSALTO_BD)")
    g.add_argument("--codigo", help="carpeta del proyecto")
    g.add_argument("--de", type=int, help="versión actual; solo hace falta si no hay base de datos")
    g = x.add_argument_group("resultado")
    g.add_argument("--detalle", action="store_true", help="enseña todos los sitios, con su código y su identificador")
    g.add_argument("--html", help="archivo del informe HTML")
    g.add_argument("--json", help="archivo del informe JSON, o - para la salida estándar")
    g.add_argument("--fallar-en", choices=GRAVEDADES, help="devuelve 1 si queda algo pendiente de esta gravedad o más")
    g.add_argument("--proyecto", help="nombre para el informe y el seguimiento")
    g.add_argument("--seguimiento", default=seg, help="conexión donde guardar el progreso (o PGSALTO_SEGUIMIENTO)")
    g.add_argument("-?", "--help", action="help", help="enseña esta ayuda")

    x = sub.add_parser("plan", add_help=False, help="crea la guía para subir un servidor, con sus comandos")
    _servidor(x)
    x.add_argument("--a", type=int, help="versión de destino; por defecto, la última")
    x.add_argument("--codigo", help="carpeta del proyecto")
    x.add_argument("--html", help="archivo donde guardarla para marcar los pasos; sin esto, la escribe en Markdown")
    x.add_argument("-?", "--help", action="help", help="enseña esta ayuda")

    x = sub.add_parser(
        "arreglar", add_help=False, help="crea en tu repositorio las migraciones que corrigen funciones y procedimientos"
    )
    _servidor(x)
    x.add_argument("-d", "--dbname", required=True, help="base de donde leer las funciones; mejor, una copia de producción")
    x.add_argument("--a", type=int, help="versión de destino; por defecto, la última")
    x.add_argument("--repo", required=True, help="carpeta del repositorio")
    x.add_argument("--framework", choices=arreglar.FRAMEWORKS, help="por defecto lo reconoce por el repositorio")
    x.add_argument("--con-claves", action="store_true", help="incluye también las funciones con contraseñas escritas")
    x.add_argument("--conexion", help="conexión de Laravel donde van las migraciones, si no es la principal")
    x.add_argument("-?", "--help", action="help", help="enseña esta ayuda")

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

    x = sub.add_parser("probar", add_help=False, help="carga el esquema en la versión de destino con Docker")
    _servidor(x).add_argument("-d", "--dbname", help="base que se prueba")
    x.add_argument("-?", "--help", action="help", help="enseña esta ayuda")
    x.add_argument("--bd", default=bd, help="lo mismo, como dirección de conexión (o PGSALTO_BD)")
    x.add_argument("--a", type=int, required=True, help="versión de destino")
    x.add_argument("--imagen", help="imagen de Docker; por defecto, postgres:VERSION")
    return p


def _resultado(o) -> tuple[Resultado, str]:
    cat = catalogo.cargar()
    a = o.a or max(cat)
    no_leidos: dict[str, str] = {}
    codigo = leer(o.codigo, no_leidos) if o.codigo else None
    nombre = Path(o.codigo).resolve().name if o.codigo else "Base de datos"

    def reglas(actual: int):
        if o.de and o.de != actual:
            raise ErrorPgsalto(f"Has indicado --de {o.de}, pero el servidor es PostgreSQL {actual}.")
        if actual == a and not o.a:
            raise ErrorPgsalto(f"El servidor ya es PostgreSQL {actual}, la última versión que conoce pgsalto.")
        return catalogo.para_salto(cat, actual, a)

    if o.host or o.port or o.username or o.dbname or not (o.bd or o.codigo):
        with Servidor(host=o.host, port=o.port, user=o.username) as s:
            res = analizar_servidor(reglas(s.version), a, s, o.dbname, codigo)
            nombre = nombre if o.codigo else s.nombre
    elif o.bd:
        with BaseDatos(o.bd) as b:
            res = analizar(reglas(b.version), b.version, a, codigo, b)
    elif o.de:
        res = analizar(catalogo.para_salto(cat, o.de, a), o.de, a, codigo)
    else:
        raise ErrorPgsalto("Indica la versión actual con --de.")
    res.no_leidos = no_leidos
    res.no_comprobadas += [(None, f"{lugar}: no se ha leído ({motivo})") for lugar, motivo in no_leidos.items()]
    return res, o.proyecto or nombre


def _mostrar(res: Resultado, nombre: str, detalle: bool, salida) -> None:
    def di(texto=""):
        print(texto, file=salida)

    abiertos = [h for h in res.hallazgos if h.estado == "pendiente"]
    for regla, hs in groupby(abiertos, key=lambda h: h.regla):
        hs = list(hs)
        di(f"{regla.gravedad.upper():5}  {regla.titulo}  [{regla.id}]")
        for h in hs if detalle else hs[:SITIOS]:
            di(f"         {h.lugar}{f':{h.linea}' if h.linea else ''}{f'  [{h.huella}]' if detalle else ''}")
            if detalle and h.fragmento:
                di(f"           {h.fragmento}")
        if not detalle and len(hs) > SITIOS:
            di(f"         y {len(hs) - SITIOS} más, con --detalle")
        di(f"       Qué hacer: {regla.arreglo}\n")

    if len(res.bases) > 1:
        ancho = max(map(len, res.bases))
        for base in res.bases:
            c = Counter(h.regla.gravedad for h in abiertos if h.lugar.startswith(base + SEPARADOR))
            di(f"{base:{ancho}}  " + (", ".join(f"{c[g]} {g}" for g in GRAVEDADES if c[g]) or "nada propio"))
        di()
    cuenta = Counter(h.regla.gravedad for h in abiertos)
    di(f"{nombre}, PostgreSQL {res.de} a {res.a}: " + ", ".join(f"{cuenta[g]} {g}" for g in GRAVEDADES) + ".")
    if res.no_comprobadas:
        di(f"No se ha podido comprobar ({len(res.no_comprobadas)}):")
        for r, motivo in res.no_comprobadas if detalle else res.no_comprobadas[:SITIOS]:
            di(f"  {f'{r.titulo}: ' if r else ''}{motivo}")
        if not detalle and len(res.no_comprobadas) > SITIOS:
            di(f"  y {len(res.no_comprobadas) - SITIOS} más, con --detalle")
    di(f"{len(res.manuales)} cambios necesitan revisión manual. Están en el informe HTML.")


def _analizar(o) -> int:
    res, nombre = _resultado(o)
    salida = sys.stderr if o.json == "-" else sys.stdout
    if o.seguimiento:
        with Seguimiento(o.seguimiento) as s:
            c = s.guardar(nombre, res)
        print(
            f"Seguimiento: {c['nuevos']} nuevos, {c['corregidos']} corregidos, {c['reabiertos']} reabiertos.\n",
            file=salida,
        )
    _mostrar(res, nombre, o.detalle, salida)
    if o.json == "-":
        print(informe.a_json(res, nombre))
        o.json = None
    for destino, generar in ((o.html, informe.html), (o.json, informe.a_json)):
        if destino:
            Path(destino).write_text(generar(res, nombre), encoding="utf-8")
            print(f"Informe: {destino}", file=salida)
    limite = GRAVEDADES.index(o.fallar_en) if o.fallar_en else -1
    return int(any(GRAVEDADES.index(h.regla.gravedad) <= limite for h in res.hallazgos if h.estado == "pendiente"))


def _plan(o) -> int:
    cat = catalogo.cargar()
    a = o.a or max(cat)
    no_leidos: dict[str, str] = {}
    with Servidor(host=o.host, port=o.port, user=o.username) as s:
        reglas = catalogo.para_salto(cat, s.version, a)
        res = analizar_servidor(reglas, a, s, None, leer(o.codigo, no_leidos) if o.codigo else None)
        datos = plan.leer_datos(s, res)
    res.no_comprobadas += [(None, f"{lugar}: no se ha leído ({motivo})") for lugar, motivo in no_leidos.items()]
    fases = plan.crear(res, datos)
    if not o.html:
        print(plan.markdown(res, s.nombre, datos, fases))
        return 0
    Path(o.html).write_text(plan.html(res, s.nombre, datos, fases), encoding="utf-8")
    print(f"{plan.resumen(datos, res, fases)}\nPlan: {o.html}")
    return 0


def _arreglar(o) -> int:
    cat = catalogo.cargar()
    a = o.a or max(cat)
    with Servidor(host=o.host, port=o.port, user=o.username) as s, s.abrir(o.dbname) as b:
        res = analizar(catalogo.para_salto(cat, b.version, a), b.version, a, None, b)
        r = arreglar.preparar(res, b, o.con_claves)
    repo = Path(o.repo)
    creadas, repetidas, lista = arreglar.escribir(r, repo, o.framework, o.conexion)
    for al_subir, titulo in ((False, "Para desplegar ya"), (True, f"Para el día de la subida a PostgreSQL {a}")):
        if grupo := [(m, ruta) for m, ruta in creadas if m.al_subir == al_subir]:
            print(f"\n{titulo}")
            for m, ruta in grupo:
                print(f"  {m.lugar}: {', '.join(x.titulo for x in m.reglas)}\n    {ruta.relative_to(repo).as_posix()}")
    print(f"\nMigraciones creadas: {len(creadas)}." + (f" Ya estaban: {repetidas}." if repetidas else ""))
    if lista:
        print(f"Por revisar a mano: {len(r.pendientes)}, en {lista.relative_to(repo).as_posix()}")
    if r.con_clave:
        print(f"Sin migración, porque llevan una contraseña escrita que acabaría en el repositorio: {', '.join(r.con_clave)}")
    return 0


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
    if o.dbname:
        o.bd = make_conninfo(dbname=o.dbname, host=o.host, port=o.port, user=o.username)
    if not o.bd:
        raise ErrorPgsalto("Indica la base con -d, con --bd o con la variable PGSALTO_BD.")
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
        ordenes = {"analizar": _analizar, "plan": _plan, "arreglar": _arreglar, "probar": _probar}
        ordenes |= {"cambios": _cambios, "estado": _estado, "marcar": _marcar}
        return ordenes[o.orden](o)
    except (ErrorPgsalto, psycopg.Error, OSError) as e:
        print(f"Error: {e}", file=sys.stderr)
        return 2
