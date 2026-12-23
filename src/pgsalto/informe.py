from __future__ import annotations

import json
from collections import Counter
from datetime import datetime
from importlib.resources import files
from itertools import groupby

from jinja2 import Environment, Template
from markupsafe import Markup

from .modelos import GRAVEDADES, Resultado


def plantilla(nombre: str) -> Template:
    leer = {n: (files("pgsalto") / n).read_text(encoding="utf-8") for n in (nombre, "estilo.css")}
    entorno = Environment(autoescape=True, trim_blocks=True, lstrip_blocks=True)
    return entorno.from_string(leer[nombre], globals={"estilo": Markup(leer["estilo.css"])})


def html(res: Resultado, proyecto: str) -> str:
    abiertos = [h for h in res.hallazgos if h.estado == "pendiente"]
    cuenta = Counter(h.regla.gravedad for h in abiertos)
    return plantilla("informe.html").render(
        res=res,
        proyecto=proyecto,
        fecha=datetime.now().strftime("%d/%m/%Y %H:%M"),
        cuenta=[(g, cuenta[g]) for g in GRAVEDADES],
        grupos=[(r, list(hs)) for r, hs in groupby(res.hallazgos, key=lambda h: h.regla)],
    )


def a_json(res: Resultado, proyecto: str) -> str:
    return json.dumps(
        {
            "proyecto": proyecto,
            "de": res.de,
            "a": res.a,
            "hallazgos": [
                {
                    "huella": h.huella, "regla": h.regla.id, "version": h.regla.version, "titulo": h.regla.titulo,
                    "gravedad": h.regla.gravedad, "confianza": h.confianza, "origen": h.origen, "lugar": h.lugar,
                    "linea": h.linea, "fragmento": h.fragmento, "arreglo": h.regla.arreglo, "estado": h.estado,
                }
                for h in res.hallazgos
            ],
            "descartadas": [{"regla": r.id, "motivo": m} for r, m in res.descartadas],
            "no_comprobadas": [{"regla": r.id if r else None, "motivo": m} for r, m in res.no_comprobadas],
            "revision_manual": [r.id for r in res.manuales],
        },
        ensure_ascii=False,
        indent=2,
    )  # fmt: skip
