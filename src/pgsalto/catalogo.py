"""Carga y valida las reglas. Añadir una versión es añadir un archivo YAML."""

from __future__ import annotations

import re
from importlib.resources import files

import yaml

from .modelos import CONFIANZAS, GRAVEDADES, MOMENTOS, Consulta, ErrorPgsalto, Patron, Regla, Sustitucion

GRUPOS = {"sql", "app", "shell", "conf"}
_CLAVES = {"id", "titulo", "cambio", "arreglo", "gravedad", "confianza", "extra", "detectar"}
_CLAVES |= {"condicion_bd", "excluir_bd", "cuando", "sustituir"}
_CLAVES_DETECTOR = {"patron", "consulta", "parametro", "en", "zona", "requiere", "salvo", "desde"}

_SQL_PARAMETRO = """
select 'parámetro ' || name, 'valor actual: ' || setting
from pg_settings where name = any(%(nombres)s) and source not in ('default', 'override')
union all
select 'parámetro de ' || coalesce('rol ' || r.rolname, 'base ' || d.datname, 'servidor'), c
from pg_db_role_setting s
cross join unnest(s.setconfig) c
left join pg_roles r on r.oid = s.setrole
left join pg_database d on d.oid = s.setdatabase
where split_part(c, '=', 1) = any(%(nombres)s)
union all
-- Las funciones en sql y plpgsql ya se leen enteras. De las demás solo se lee el cuerpo.
select 'función ' || p.oid::regprocedure, c
from pg_proc p join pg_language l on l.oid = p.prolang cross join unnest(p.proconfig) c
where l.lanname not in ('sql', 'plpgsql') and split_part(c, '=', 1) = any(%(nombres)s)
"""


def _regex(texto: str | None, donde: str) -> re.Pattern | None:
    if texto is None:
        return None
    try:
        return re.compile(texto, re.IGNORECASE | re.MULTILINE)
    except re.error as e:
        raise ErrorPgsalto(f"{donde}: expresión regular no válida: {e}") from e


def _regla(d: dict, version: int, fuente: str) -> Regla:
    ident = d.get("id", "(sin id)")

    def exigir(ok, mensaje: str) -> None:
        if not ok:
            raise ErrorPgsalto(f"Regla {ident} (versión {version}): {mensaje}")

    exigir(not (sobran := set(d) - _CLAVES), f"claves desconocidas: {sobran}")
    exigir(d.get("id") and d.get("titulo") and d.get("cambio"), "faltan id, titulo o cambio")
    exigir(ident.startswith(f"PG{version}-"), f"el id debe empezar por PG{version}-")
    exigir(d.get("gravedad", "info") in GRAVEDADES, "gravedad no válida")
    exigir(d.get("confianza", "revisar") in CONFIANZAS, "confianza no válida")
    exigir(d.get("cuando", "antes") in MOMENTOS, "cuando no válido")

    patrones, consultas = [], []
    for det in d.get("detectar", []):
        exigir(not (sobran := set(det) - _CLAVES_DETECTOR), f"claves desconocidas en detectar: {sobran}")
        exigir(len({"patron", "consulta", "parametro"} & set(det)) == 1, "usa patron, consulta o parametro")
        en = tuple(det.get("en", ["sql", "app"]))
        exigir(set(en) <= GRUPOS, f"'en' solo admite {sorted(GRUPOS)}")
        exigir(det.get("zona") in (None, "codigo", "todo"), "zona no válida")
        if "consulta" in det:
            consultas.append(Consulta(det["consulta"], det.get("desde", 0)))
        elif "parametro" in det:
            nombres = det["parametro"]
            n = "(?:" + "|".join(map(re.escape, nombres)) + ")"
            patrones.append(Patron(_regex(rf"\b{n}\b", ident), ("app", "shell", "conf")))
            # En SQL, el nombre suelto puede ser una columna propia: solo cuenta si se usa como parámetro.
            uso = (
                rf"\bSET\s+(?:(?:SESSION|LOCAL)\s+)?\"?{n}\b\"?\s*(?:=|TO\b|')|\b(?:SHOW|RESET)\s+\"?{n}\b"
                rf"|'{n}'(?!\s*,\s*true\b)|-c\s*{n}\s*="
            )
            patrones.append(Patron(_regex(uso, ident), ("sql",)))
            consultas.append(Consulta(_SQL_PARAMETRO, 0, {"nombres": nombres}))
        else:
            patrones.append(
                Patron(
                    _regex(det["patron"], ident),
                    en,
                    det.get("zona"),
                    _regex(det.get("requiere"), ident),
                    _regex(det.get("salvo"), ident),
                )
            )
    exigir(not d.get("detectar") or d.get("arreglo"), "una regla con detección necesita 'arreglo'")
    sustituciones = []
    for s in d.get("sustituir", []):
        exigir({"patron", "por"} <= set(s) <= {"patron", "por", "cabecera", "salvo"}, "sustituir necesita patron y por")
        sustituciones.append(
            Sustitucion(_regex(s["patron"], ident), s["por"], s.get("cabecera", False), _regex(s.get("salvo"), ident))
        )
    cond = d.get("condicion_bd")
    excl = d.get("excluir_bd")
    return Regla(
        id=ident,
        version=version,
        titulo=d["titulo"],
        cambio=d["cambio"].strip(),
        fuente=fuente,
        gravedad=d.get("gravedad", "info"),
        confianza=d.get("confianza", "revisar"),
        arreglo=d.get("arreglo", "").strip(),
        extra=d.get("extra", False),
        cuando=d.get("cuando", "antes"),
        patrones=tuple(patrones),
        consultas=tuple(consultas),
        sustituciones=tuple(sustituciones),
        condicion=Consulta(cond["consulta"], cond.get("desde", 0)) if cond else None,
        condicion_motivo=cond["motivo"] if cond else "",
        excluir=Consulta(excl["consulta"], excl.get("desde", 0)) if excl else None,
    )


def cargar(carpeta=None) -> dict[int, list[Regla]]:
    carpeta = carpeta or files("pgsalto") / "catalogo"
    catalogo: dict[int, list[Regla]] = {}
    ids: set[str] = set()
    for archivo in sorted(carpeta.iterdir(), key=lambda p: p.name):
        if not archivo.name.endswith(".yaml"):
            continue
        datos = yaml.safe_load(archivo.read_text(encoding="utf-8"))
        reglas = [_regla(d, datos["version"], datos["fuente"]) for d in datos["cambios"]]
        for r in reglas:
            if r.id in ids:
                raise ErrorPgsalto(f"Regla repetida: {r.id}")
            ids.add(r.id)
        catalogo[datos["version"]] = reglas
    return catalogo


def para_salto(catalogo: dict[int, list[Regla]], de: int, a: int) -> list[Regla]:
    """Todas las reglas de las versiones que se cruzan: de 14 a 18 son la 15, 16, 17 y 18."""
    if a <= de:
        raise ErrorPgsalto(f"La versión de destino ({a}) debe ser mayor que la de origen ({de}).")
    primera = min(filter(None, catalogo)) - 1
    if de < primera:
        raise ErrorPgsalto(f"pgsalto conoce los cambios desde la {primera}, y tu versión es la {de}.")
    faltan = [v for v in range(de + 1, a + 1) if v not in catalogo]
    if faltan:
        disponibles = f"{primera} a {max(catalogo)}"
        raise ErrorPgsalto(f"No hay catálogo para la versión {faltan}. Saltos disponibles: de {disponibles}.")
    # La versión 0 guarda lo que impide pg_upgrade en cualquier salto.
    return [r for v in (0, *range(de + 1, a + 1)) for r in catalogo.get(v, [])]
