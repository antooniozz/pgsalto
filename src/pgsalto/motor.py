"""Aplica las reglas de un salto a la base de datos y al código."""

from __future__ import annotations

import bisect
import re
from collections.abc import Iterable

import psycopg

from .base_datos import BaseDatos, Servidor
from .lexico import APP, CADENA, CODIGO, clasificar, vista
from .modelos import (
    GRAVEDADES,
    SEPARADOR,
    ErrorPgsalto,
    Fuente,
    Hallazgo,
    Patron,
    Regla,
    Resultado,
    poner_huellas,
)

VENTANA_SALVO = 5  # líneas alrededor de la coincidencia donde se busca la excepción
VENTANA_VERSION = 40
_MIRA_VERSION = re.compile(r"server_version|version_num\b", re.IGNORECASE)
# Dos cadenas seguidas unidas con || en SQL, o con + y . en los demás lenguajes.
_UNION = re.compile(r"""['"]\s*(\|\||[+.])\s*[eErRuUbBfF]{0,2}['"]""")
# Contraseñas que no deben salir en el informe: password = 'x', "password": "x", DB_PASSWORD=x y usuario:x@servidor.
# En PL/pgSQL también con := y con el tipo delante: v_clave text := 'x'.
_CADENA = r"""(?:"[^"]*"?|'(?:[^']|'')*'?)"""
_NOMBRE_SECRETO = r"\b\w*(?:password|passwd|pwd|contrase[nñ]a|secret|api_?key)\b"
_SECRETO = re.compile(rf"""({_NOMBRE_SECRETO}["']?\s*(?:=>|:=|[=:])?\s*)({_CADENA}|(?<=[=:])(?!=)[^\s'"]+)""", re.IGNORECASE)
_SECRETO_DECLARADO = re.compile(
    rf"((?:{_NOMBRE_SECRETO}|\b\w*clave\w*)(?:\s+(?:constant\s+)?\w+(?:\s*\([\d, ]+\))?(?:\s+not\s+null)?)?"
    rf"\s*(?::=|\bdefault\b)\s*){_CADENA}",
    re.IGNORECASE,
)
_CLAVE_EN_URL = re.compile(r"""(://[^:/\s@]+:)[^\s'"]+(?=@)""")
_DEL_SERVIDOR = ("servidor", "rol", "parámetro ", "base de datos", "tablespace", "pg_hba.conf", "transacción ")
_ESCAPE = re.compile(r"(?<!\\)\\[nrt]")  # \n, \r y \t escritos dentro de una cadena


class Texto:
    """Un texto con sus vistas ya calculadas, para no repetir el trabajo en cada regla."""

    def __init__(self, fuente: Fuente):
        self.fuente = fuente
        self.grupo = "app" if fuente.lenguaje in APP or fuente.lenguaje == "otro" else fuente.lenguaje
        self.clases = clasificar(fuente.texto, fuente.lenguaje)
        self.inicios = [0] + [i + 1 for i, ch in enumerate(fuente.texto) if ch == "\n"]
        self.lineas = fuente.texto.splitlines()
        self._vistas: dict[tuple, str] = {}
        self._unidas: dict[str | None, tuple[str, list[int]] | None] = {}

    def ver(self, zona: str | None) -> str:
        if zona is None:
            # En PHP, Java o Python el SQL vive dentro de cadenas. En XML y el resto, en todo el texto.
            solo_cadenas = self.grupo == "app" and self.fuente.lenguaje not in ("xml", "otro")
            visibles = (CADENA,) if solo_cadenas else (CODIGO, CADENA)
        else:
            visibles = (CODIGO,) if zona == "codigo" else (CODIGO, CADENA)
        if visibles not in self._vistas:
            texto = vista(self.fuente.texto, self.clases, visibles)
            if self.grupo in ("sql", "app") and CADENA in visibles:
                texto = _ESCAPE.sub(lambda m: "  " if self.clases[m.start()] == CADENA else m.group(), texto)
            self._vistas[visibles] = texto
        return self._vistas[visibles]

    def unido(self, zona: str | None) -> tuple[str, list[int]] | None:
        """La vista con las cadenas concatenadas en una sola, y la posición original de cada carácter."""
        if zona == "codigo" or self.grupo not in ("sql", "app"):
            return None
        if zona not in self._unidas:
            texto, clases, trozos, posiciones, i = self.ver(zona), self.clases, [], [], 0
            for m in _UNION.finditer(self.fuente.texto):
                extremos = clases[m.start()], clases[m.end() - 1]
                une = (m[1] == "||") == (self.grupo == "sql") and clases[m.start(1)] == CODIGO
                if une and extremos == (CADENA, CADENA):
                    trozos.append(texto[i : m.start()])
                    posiciones += range(i, m.start())
                    i = m.end()
            unido = "".join([*trozos, texto[i:]]), [*posiciones, *range(i, len(texto))]
            self._unidas[zona] = unido if trozos else None
        return self._unidas[zona]

    def contiene(self, regex: re.Pattern) -> bool:
        unido = self.unido("todo")
        return bool(regex.search(self.ver("todo")) or unido and regex.search(unido[0]))

    def _posiciones(self, p: Patron) -> Iterable[int]:
        for m in p.regex.finditer(self.ver(p.zona)):
            yield m.start() + len(m.group()) - len(m.group().lstrip())
        if unido := self.unido(p.zona):
            for m in p.regex.finditer(unido[0]):
                pos = m.start() + len(m.group()) - len(m.group().lstrip())
                yield unido[1][min(pos, len(unido[1]) - 1)]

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
        if p.requiere and not self.contiene(p.requiere):
            return
        vistas = set()
        for pos in self._posiciones(p):
            linea = self.linea(pos)
            if linea in vistas:
                continue
            if p.salvo:
                cerca = self.ver("todo").splitlines()[max(0, linea - 1 - VENTANA_SALVO) : linea + VENTANA_SALVO]
                if p.salvo.search("\n".join(cerca)):
                    continue
            vistas.add(linea)
            en_cadena = self.grupo == "sql" and pos < len(self.clases) and self.clases[pos] == CADENA
            yield linea, tapar(self.lineas[linea - 1].strip())[:200], en_cadena


def tapar(texto: str) -> str:
    for patron in (_SECRETO_DECLARADO, _SECRETO, _CLAVE_EN_URL):
        texto = patron.sub(r"\1***", texto)
    return texto


def _error_bd(e: psycopg.Error) -> str:
    if isinstance(e, psycopg.errors.InsufficientPrivilege):
        return "el usuario de la conexión no tiene permiso para esta comprobación"
    return str(e).splitlines()[0]


def analizar(
    reglas: list[Regla], de: int, a: int, codigo: Iterable[Fuente] | None = None, bd: BaseDatos | None = None
) -> Resultado:
    res = Resultado(de, a, reglas=reglas)
    textos: list[Texto] = []
    if bd:
        objetos = bd.objetos()
        res.origenes.add("bd")
        res.objetos = len(objetos)
        textos += map(Texto, objetos)
    if codigo is not None:
        archivos = [Texto(f) for f in codigo]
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

        fuera = set()
        if bd and regla.excluir and bd.version >= regla.excluir.desde:
            try:
                fuera = {lugar for (lugar,) in bd.consultar(regla.excluir)}
            except psycopg.Error as e:
                res.no_comprobadas.append((regla, _error_bd(e)))

        for t in textos:
            if t.fuente.origen == "bd" and t.fuente.lugar in fuera:
                continue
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

    if bd:
        # Si una vista no se puede crear en la versión nueva, las que la usan tampoco.
        rotas = {h.lugar: h.regla for h in reversed(res.hallazgos) if h.origen == "bd" and h.regla.gravedad == "alta"}
        for lugar, base in bd.vistas_dependientes():
            if base in rotas and lugar not in rotas:
                res.hallazgos.append(Hallazgo(rotas[base], "bd", lugar, None, f"depende de {base}", "probable"))

    return _terminar(res)


def _terminar(res: Resultado) -> Resultado:
    res.hallazgos.sort(key=lambda h: (GRAVEDADES.index(h.regla.gravedad), h.regla.id, h.lugar, h.linea or 0))
    poner_huellas(res.hallazgos)
    return res


def analizar_servidor(
    reglas: list[Regla], a: int, servidor: Servidor, bases: list[str] | None = None, codigo: Iterable[Fuente] | None = None
) -> Resultado:
    """Junta en un resultado todas las bases del servidor, su configuración y, si se da, el código."""
    de = servidor.version
    total = Resultado(de, a, reglas=reglas, origenes={"bd"})
    vistos, sin_comprobar, descartadas = set(), {}, []
    for base in bases or servidor.bases():
        try:
            with servidor.abrir(base) as bd:
                res = analizar(reglas, de, a, None, bd)
        except (ErrorPgsalto, psycopg.Error) as e:
            total.no_comprobadas.append((None, f"base {base}: no se ha podido analizar ({str(e).strip()})"))
            continue
        total.bases.append(base)
        total.objetos += res.objetos
        total.manuales = res.manuales
        descartadas.append({r.id: (r, motivo) for r, motivo in res.descartadas})
        for r, motivo in res.no_comprobadas:
            sin_comprobar[r.id, motivo] = (r, motivo)
        for h in res.hallazgos:
            if not h.lugar.startswith(_DEL_SERVIDOR):
                h.lugar = f"{base}{SEPARADOR}{h.lugar}"
            clave = (h.regla.id, h.lugar, h.linea, h.fragmento)
            if clave not in vistos:
                vistos.add(clave)
                total.hallazgos.append(h)
    if not total.bases:
        raise ErrorPgsalto("\n".join(["No se ha podido analizar ninguna base.", *(m for _, m in total.no_comprobadas)]))
    total.no_comprobadas += sin_comprobar.values()
    # Una regla solo se descarta si no afecta a ninguna base.
    comunes = set.intersection(*map(set, descartadas))
    total.descartadas = [descartadas[0][i] for i in descartadas[0] if i in comunes]

    aplicables = [r for r in reglas if r.id not in comunes]
    try:
        total.hallazgos += analizar(aplicables, de, a, servidor.primera.configuracion()).hallazgos
    except psycopg.Error as e:
        total.no_comprobadas.append((None, f"postgresql.conf y pg_hba.conf: {_error_bd(e)}"))
    if codigo is not None:
        res = analizar(aplicables, de, a, codigo)
        total.hallazgos += res.hallazgos
        total.archivos = res.archivos
        total.origenes.add("codigo")
    return _terminar(total)
