from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field

GRAVEDADES = ("alta", "media", "baja", "info")
SEPARADOR = " » "  # entre la base de datos y el objeto, al analizar un servidor completo
# Cuándo se arregla: antes de subir, porque impide subir, a la vez que se sube, después, o el propio plan.
MOMENTOS = ("antes", "bloquea", "a_la_vez", "despues", "dia")
CONFIANZAS = ("segura", "probable", "revisar")


class ErrorPgsalto(Exception):
    """Error que se enseña al usuario sin traza."""


@dataclass(frozen=True)
class Patron:
    regex: re.Pattern
    en: tuple[str, ...]
    zona: str | None = None
    requiere: re.Pattern | None = None
    salvo: re.Pattern | None = None


@dataclass(frozen=True)
class Consulta:
    sql: str
    desde: int = 0
    params: dict | None = None


@dataclass(frozen=True)
class Sustitucion:
    """Un arreglo que se puede hacer solo, porque no cambia lo que hace el código."""

    regex: re.Pattern
    por: str
    cabecera: bool = False  # actúa en los ajustes de la función, no en su cuerpo
    salvo: re.Pattern | None = None


@dataclass(frozen=True)
class Regla:
    id: str
    version: int
    titulo: str
    cambio: str
    fuente: str
    gravedad: str = "info"
    confianza: str = "revisar"
    arreglo: str = ""
    extra: bool = False
    cuando: str = "antes"
    patrones: tuple[Patron, ...] = ()
    consultas: tuple[Consulta, ...] = ()
    sustituciones: tuple[Sustitucion, ...] = ()
    condicion: Consulta | None = None
    condicion_motivo: str = ""
    excluir: Consulta | None = None  # lugares de la base donde los patrones no aplican

    @property
    def automatica(self) -> bool:
        return bool(self.patrones or self.consultas)


@dataclass(frozen=True)
class Fuente:
    """Un texto que analizar: un archivo o un objeto de la base de datos."""

    origen: str  # "codigo" o "bd"
    lugar: str
    lenguaje: str
    texto: str


@dataclass
class Hallazgo:
    regla: Regla
    origen: str
    lugar: str
    linea: int | None
    fragmento: str
    confianza: str
    huella: str = ""
    estado: str = "pendiente"
    nota: str = ""


@dataclass
class Resultado:
    de: int
    a: int
    hallazgos: list[Hallazgo] = field(default_factory=list)
    manuales: list[Regla] = field(default_factory=list)
    descartadas: list[tuple[Regla, str]] = field(default_factory=list)
    no_comprobadas: list[tuple[Regla | None, str]] = field(default_factory=list)
    reglas: list[Regla] = field(default_factory=list)
    origenes: set[str] = field(default_factory=set)
    no_leidos: dict[str, str] = field(default_factory=dict)
    bases: list[str] = field(default_factory=list)  # solo al analizar un servidor completo
    archivos: int = 0
    objetos: int = 0


def poner_huellas(hallazgos: list[Hallazgo]) -> None:
    """Identifica cada hallazgo sin usar la línea, para que siga siendo el mismo si el código se mueve."""
    vistos: dict[tuple, int] = {}
    for h in hallazgos:
        clave = (h.regla.id, h.origen, h.lugar, re.sub(r"\s+", " ", h.fragmento).strip().lower())
        n = vistos[clave] = vistos.get(clave, 0) + 1
        h.huella = hashlib.sha256("\x1f".join((*clave, str(n))).encode()).hexdigest()[:12]
