"""Separa código, comentarios y cadenas para que las reglas miren solo donde toca.

No es un analizador sintáctico completo. Clasifica cada carácter y conserva las posiciones,
que es lo que hace falta para dar la línea exacta y no avisar por un comentario.
"""

from __future__ import annotations

import re

CODIGO, COMENTARIO, CADENA = 0, 1, 2

SQL = {"sql"}
APP = {"php", "java", "python", "js", "go", "csharp", "xml"}

_DOLAR = re.compile(r"\$(?:[A-Za-z_\u0080-\uffff][\w\u0080-\uffff]*)?\$")
# Textos que nunca se ejecutan: el mensaje de RAISE, y RETURN 'frase'; si no empieza como una orden SQL.
_RAISE = re.compile(r"\bRAISE\s+(?:(?:DEBUG|LOG|INFO|NOTICE|WARNING|EXCEPTION)\s*)?E?(?=')", re.IGNORECASE)
_RETURN = re.compile(
    r"\bRETURN\s+E?(?='(?!\s*(?:SELECT|WITH|INSERT|UPDATE|DELETE|MERGE|CALL|DO|SET|SHOW|RESET|ALTER|CREATE|DROP"
    r"|GRANT|REVOKE|COPY|TRUNCATE|REFRESH|REINDEX|ANALYZE|VACUUM|EXPLAIN|FETCH|LOCK|EXECUTE|BEGIN)\b))",
    re.IGNORECASE,
)
_HEREDOC = re.compile(r"<<<[ \t]*(['\"]?)(\w+)\1[ \t]*\r?\n")


def _marcar(clases: bytearray, ini: int, fin: int, clase: int) -> None:
    clases[ini:fin] = bytes([clase]) * (fin - ini)


def _fin_cadena(t: str, i: int, fin: int, cierre: str, escape: bool, doblada: bool) -> int:
    """Posición justo después del cierre de la cadena cuyo contenido empieza en i."""
    n = len(cierre)
    while i < fin:
        if escape and t[i] == "\\":
            i += 2
        elif t.startswith(cierre, i):
            if doblada and t.startswith(cierre, i + n):
                i += 2 * n
            else:
                return min(i + n, fin)
        else:
            i += 1
    return fin


def _sql(t: str, c: bytearray, i: int, fin: int) -> None:
    while i < fin:
        ch = t[i]
        if t.startswith("--", i):
            j = t.find("\n", i, fin)
            j = fin if j < 0 else j
            _marcar(c, i, j, COMENTARIO)
            i = j
        elif t.startswith("/*", i):
            j, nivel = i + 2, 1  # en PostgreSQL los comentarios se anidan
            while j < fin and nivel:
                if t.startswith("/*", j):
                    nivel, j = nivel + 1, j + 2
                elif t.startswith("*/", j):
                    nivel, j = nivel - 1, j + 2
                else:
                    j += 1
            j = min(j, fin)
            _marcar(c, i, j, COMENTARIO)
            i = j
        elif ch == "'":
            escape = i > 0 and t[i - 1] in "eE" and not (i > 1 and (t[i - 2].isalnum() or t[i - 2] == "_"))
            j = _fin_cadena(t, i + 1, fin, "'", escape, True)
            _marcar(c, i, j, CADENA)
            i = j
        elif ch == '"':
            i = _fin_cadena(t, i + 1, fin, '"', False, True)
        elif ch == "$" and (m := _DOLAR.match(t, i, fin)) and not (i and (t[i - 1].isalnum() or t[i - 1] == "_")):
            cierre = t.find(m.group(), m.end(), fin)
            if cierre < 0:
                i = m.end()
            else:
                _sql(t, c, m.end(), cierre)  # el cuerpo de una función también es código
                i = cierre + len(m.group())
        else:
            i += 1


def _tipo_c(t: str, c: bytearray, i: int, fin: int, leng: str) -> None:
    while i < fin:
        ch = t[i]
        if t.startswith("//", i) or (leng == "php" and ch == "#" and not t.startswith("#[", i)):
            j = t.find("\n", i, fin)
            j = fin if j < 0 else j
            _marcar(c, i, j, COMENTARIO)
            i = j
        elif t.startswith("/*", i):
            j = t.find("*/", i + 2, fin)
            j = fin if j < 0 else j + 2
            _marcar(c, i, j, COMENTARIO)
            i = j
        elif leng == "php" and (m := _HEREDOC.match(t, i, fin)):
            cierre = re.compile(r"^[ \t]*" + re.escape(m.group(2)) + r"\b", re.MULTILINE).search(t, m.end(), fin)
            j = cierre.end() if cierre else fin
            _marcar(c, i, j, CADENA)
            i = j
        elif t.startswith('"""', i):
            j = _fin_cadena(t, i + 3, fin, '"""', True, False)
            _marcar(c, i, j, CADENA)
            i = j
        elif ch in "'\"" or (ch == "`" and leng in ("js", "go")):
            j = _fin_cadena(t, i + 1, fin, ch, not (ch == "`" and leng == "go"), False)
            _marcar(c, i, j, CADENA)
            i = j
        else:
            i += 1


def _php(t: str, c: bytearray) -> None:
    i = 0
    while (ini := t.find("<?", i)) >= 0:
        fin = t.find("?>", ini)
        fin = len(t) if fin < 0 else fin
        _tipo_c(t, c, ini + 2, fin, "php")
        i = fin + 2


def _python(t: str, c: bytearray) -> None:
    i, fin = 0, len(t)
    while i < fin:
        if t[i] == "#":
            j = t.find("\n", i)
            j = fin if j < 0 else j
            _marcar(c, i, j, COMENTARIO)
            i = j
        elif t[i] in "'\"":
            cierre = t[i] * 3 if t.startswith(t[i] * 3, i) else t[i]
            j = _fin_cadena(t, i + len(cierre), fin, cierre, True, False)
            _marcar(c, i, j, CADENA)
            i = j
        else:
            i += 1


def _mensajes(t: str, c: bytearray) -> None:
    for patron in (_RAISE, _RETURN):
        for m in patron.finditer(t):
            i = j = m.end()
            if c[m.start()] != CODIGO or c[i] != CADENA:
                continue
            while j < len(t) and c[j] == CADENA:
                j += 1
            frase = re.search(r"\S\s+\S", t[i:j]) and re.match(r"\s*;", t[j:])
            if patron is _RAISE or frase:
                _marcar(c, i, j, COMENTARIO)


def clasificar(texto: str, lenguaje: str) -> bytearray:
    c = bytearray(len(texto))
    if lenguaje == "sql":
        _sql(texto, c, 0, len(texto))
        _mensajes(texto, c)
    elif lenguaje == "php":
        _php(texto, c)
    elif lenguaje == "python":
        _python(texto, c)
    elif lenguaje in ("java", "js", "go", "csharp"):
        _tipo_c(texto, c, 0, len(texto), lenguaje)
    elif lenguaje == "xml":
        for m in re.finditer(r"<!--.*?-->", texto, re.DOTALL):
            _marcar(c, *m.span(), COMENTARIO)
    elif lenguaje in ("shell", "conf"):
        for m in re.finditer(r"(?:^|(?<=\s))#[^\n]*", texto, re.MULTILINE):
            _marcar(c, *m.span(), COMENTARIO)
    return c


def vista(texto: str, clases: bytearray, visibles: tuple[int, ...]) -> str:
    """El mismo texto, con espacios en lo que no interesa. Mantiene longitud y saltos de línea."""
    return "".join(ch if ch in "\r\n" or k in visibles else " " for ch, k in zip(texto, clases, strict=True))
