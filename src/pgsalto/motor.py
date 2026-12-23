"""Aplica las reglas de un salto a la base de datos y al código."""

from __future__ import annotations

import bisect
import re
from collections.abc import Iterable

import psycopg

from .base_datos import BaseDatos
from .lexico import APP, CADENA, CODIGO, clasificar, vista
from .modelos import GRAVEDADES, Fuente, Hallazgo, Patron, Regla, Resultado, poner_huellas

VENTANA_SALVO = 5  # líneas alrededor de la coincidencia donde se busca la excepción
VENTANA_VERSION = 40
_MIRA_VERSION = re.compile(r"server_version|version_num\b", re.IGNORECASE)


class _Texto:
    """Un texto con sus vistas ya calculadas, para no repetir el trabajo en cada regla."""

    def __init__(self, fuente: Fuente):
        self.fuente = fuente
        self.grupo = "app" if fuente.lenguaje in APP or fuente.lenguaje == "otro" else fuente.lenguaje
        self.clases = clasificar(fuente.texto, fuente.lenguaje)
        self.inicios = [0] + [i + 1 for i, ch in enumerate(fuente.texto) if ch == "\n"]
        self.lineas = fuente.texto.splitlines()
        self._vistas: dict[tuple, str] = {}

    def ver(self, zona: str | None) -> str:
        if zona is None:
            # En PHP, Java o Python el SQL vive dentro de cadenas. En XML y el resto, en todo el texto.
            solo_cadenas = self.grupo == "app" and self.fuente.lenguaje not in ("xml", "otro")
            visibles = (CADENA,) if solo_cadenas else (CODIGO, CADENA)
        else:
            visibles = (CODIGO,) if zona == "codigo" else (CODIGO, CADENA)
        if visibles not in self._vistas:
            self._vistas[visibles] = vista(self.fuente.texto, self.clases, visibles)
        return self._vistas[visibles]

    def linea(self, pos: int) -> int:
        return bisect.bisect_right(self.inicios, pos)

    def mira_version(self, linea: int) -> bool:
        """Si el código comprueba la versión del servidor, puede que ya contemple el cambio."""
        lineas = self.ver("todo").splitlines()
        if self.fuente.origen == "codigo":
            lineas = lineas[max(0, linea - 1 - VENTANA_VERSION) : linea + VENTANA_VERSION]
        return bool(_MIRA_VERSION.search("\n".join(lineas)))

    def buscar(self, p: Patron) -> Iterable[tuple[int, str, bool]]:
        if self.grupo not in p.en:
            return
        texto = self.ver(p.zona)
        if p.requiere and not p.requiere.search(self.ver("todo")):
            return
        vistas = set()
        for m in p.regex.finditer(texto):
            pos = m.start() + len(m.group()) - len(m.group().lstrip())
            linea = self.linea(pos)
            if linea in vistas:
                continue
            if p.salvo:
                cerca = self.ver("todo").splitlines()[max(0, linea - 1 - VENTANA_SALVO) : linea + VENTANA_SALVO]
                if p.salvo.search("\n".join(cerca)):
                    continue
            vistas.add(linea)
            en_cadena = self.grupo == "sql" and pos < len(self.clases) and self.clases[pos] == CADENA
            yield linea, self.lineas[linea - 1].strip()[:200], en_cadena


def _error_bd(e: psycopg.Error) -> str:
    if isinstance(e, psycopg.errors.InsufficientPrivilege):
        return "el usuario de la conexión no tiene permiso para esta comprobación"
    return str(e).splitlines()[0]


def analizar(
    reglas: list[Regla], de: int, a: int, codigo: Iterable[Fuente] | None = None, bd: BaseDatos | None = None
) -> Resultado:
    res = Resultado(de, a, reglas=reglas)
    textos: list[_Texto] = []
    if bd:
        objetos = bd.objetos()
        res.origenes.add("bd")
        res.objetos = len(objetos)
        textos += map(_Texto, objetos)
    if codigo is not None:
        archivos = [_Texto(f) for f in codigo]
        res.origenes.add("codigo")
        res.archivos = len(archivos)
        textos += archivos

    for regla in reglas:
        if not regla.automatica:
            res.manuales.append(regla)
            continue
        if bd and regla.condicion and bd.version >= regla.condicion.desde:
            try:
                if not bd.consultar(regla.condicion)[0][0]:
                    res.descartadas.append((regla, regla.condicion_motivo))
                    continue
            except psycopg.Error as e:
                res.no_comprobadas.append((regla, _error_bd(e)))

        for t in textos:
            lineas = {}
            for p in regla.patrones:
                for linea, fragmento, en_cadena in t.buscar(p):
                    lineas.setdefault(linea, (fragmento, en_cadena))
            for linea, (fragmento, en_cadena) in sorted(lineas.items()):
                # Dentro de una cadena SQL puede ser SQL dinámico o un simple mensaje.
                confianza = "probable" if en_cadena and regla.confianza == "segura" else regla.confianza
                if t.mira_version(linea):
                    confianza = "revisar"
                res.hallazgos.append(
                    Hallazgo(regla, t.fuente.origen, t.fuente.lugar, linea, fragmento, confianza)
                )

        for c in regla.consultas:
            if not bd:
                if not regla.patrones:
                    res.no_comprobadas.append((regla, "hace falta conectar con la base de datos"))
                    break
                continue
            if bd.version < c.desde:
                continue
            try:
                for lugar, detalle in bd.consultar(c):
                    res.hallazgos.append(Hallazgo(regla, "bd", lugar, None, detalle or "", regla.confianza))
            except psycopg.Error as e:
                res.no_comprobadas.append((regla, _error_bd(e)))

    res.hallazgos.sort(key=lambda h: (GRAVEDADES.index(h.regla.gravedad), h.regla.id, h.lugar, h.linea or 0))
    poner_huellas(res.hallazgos)
    return res
