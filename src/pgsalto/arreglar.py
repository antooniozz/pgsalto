"""Escribe las migraciones que corrigen funciones y procedimientos. Solo crea archivos: no ejecuta nada."""

from __future__ import annotations

import re
import unicodedata
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from hashlib import md5
from itertools import groupby
from pathlib import Path

from .base_datos import BaseDatos
from .lexico import CADENA
from .modelos import ErrorPgsalto, Fuente, Hallazgo, Regla, Resultado
from .motor import Texto
from .plan import ATOMICAS, momento

FRAMEWORKS = ("laravel", "sql")
_FIRMAS = """
select case p.prokind when 'p' then 'procedimiento ' else 'función ' end
       || format('%I.%I(%s)', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid)),
       n.nspname || '_' || p.proname, p.oid::regprocedure::text
from pg_proc p join pg_namespace n on n.oid = p.pronamespace join pg_language l on l.oid = p.prolang
where l.lanname in ('sql', 'plpgsql') and p.oid >= 16384 and p.prokind in ('f', 'p', 'w')"""
_CUERPO = re.compile(r"^AS (\$\w+\$)(.*)\1\s*\Z", re.DOTALL | re.MULTILINE)
# Una contraseña escrita: password := 'x', o 'host=... password=x' dentro de una cadena.
_NOMBRES = r"(?:password|passwd|pwd|contrase[nñ]a|secret|api_?key)\w*"
_CLAVE = re.compile(
    rf"{_NOMBRES}\s*(?:=>|=)?\s*'[^'\s]+'"
    # En una asignación o declaración, con su tipo delante: password text := 'x'. Aquí también vale «clave».
    rf"|(?:{_NOMBRES}|clave\w*)(?:\s+(?:constant\s+)?\w+(?:\s*\([\d, ]+\))?(?:\s+not\s+null)?)?\s*(?::=|\bdefault\b)\s*"
    r"'[^'\s]+'(?=\s*;)",
    re.IGNORECASE,
)
_CLAVE_EN_CADENA = re.compile(r"\b(?:password|passwd|pwd)=[^\s';]+|://[^:/\s@']+:[^@\s']+@", re.IGNORECASE)
_PARECE_SQL = re.compile(r"\b(SELECT|INSERT|UPDATE|DELETE|FROM|JOIN|WHERE|SET|WITH)\b", re.IGNORECASE)
_NO_SON_CODIGO = ("servidor", "rol", "parámetro ", "base de datos", "tablespace", "transacción ", "archivo ", "extensión ")


@dataclass
class Migracion:
    lugar: str
    nombre: str  # esquema_función
    firma: str
    viejo: str
    nuevo: str
    al_subir: bool  # solo funciona en la versión nueva
    reglas: list[Regla]


@dataclass
class Arreglos:
    a: int
    migraciones: list[Migracion] = field(default_factory=list)
    pendientes: list[Hallazgo] = field(default_factory=list)
    con_clave: list[str] = field(default_factory=list)


def _lineas(regla: Regla, t: Texto) -> set[int]:
    return {linea for p in regla.patrones for linea, _, _ in t.buscar(p)}


def _cursores(regla: Regla, t: Texto) -> list[tuple[int, int, str]]:
    """Da a cada cursor el nombre de su variable justo antes de abrirlo, que es lo que hacía PostgreSQL 15."""
    ver, cambios = t.ver("codigo"), []
    nombres = {m[1].lower() for p in regla.patrones for m in p.regex.finditer(t.ver(p.zona))}
    for m in re.finditer(r"\bOPEN\s+(\w+)\b(?!\s+(?:NO\s+SCROLL|SCROLL|FOR)\b)", ver, re.IGNORECASE):
        if m[1].lower() in nombres:
            cambios.append((m.start(), m.start(), f"{m[1]} := '{m[1].lower()}'; "))
    return cambios


def _sustituciones(regla: Regla, t: Texto) -> list[tuple[int, int, str]]:
    texto, ver, lineas, cambios = t.fuente.texto, t.ver("todo"), _lineas(regla, t), []
    cuerpo = _CUERPO.search(texto)
    inicio = cuerpo.start(2) if cuerpo else len(texto)
    for s in regla.sustituciones:
        if s.salvo and s.salvo.search(ver):
            continue
        for m in s.regex.finditer(ver):
            i, j = m.span()
            tocadas = range(t.linea(i), t.linea(max(i, j - 1)) + 1)
            # La cabecera es la firma: cambiarla rompería a quien llama a la función.
            if s.cabecera != (i < inicio) or not lineas.intersection(tocadas) or texto[i:j] != ver[i:j]:
                continue
            if t.clases[i] == CADENA and not s.cabecera and not _es_sql(t, i):
                continue
            cambios.append((i, j, m.expand(s.por)))
    return cambios


def _es_sql(t: Texto, i: int) -> bool:
    """Si la cadena que contiene la posición i es SQL dinámico, y no un mensaje."""
    ini = fin = i
    while ini and t.clases[ini - 1] == CADENA:
        ini -= 1
    while fin < len(t.clases) and t.clases[fin] == CADENA:
        fin += 1
    return bool(_PARECE_SQL.search(t.fuente.texto[ini:fin]))


def corregir(texto: str, regla: Regla) -> str | None:
    """El texto con la regla resuelta del todo, o None si hace falta que lo mire una persona."""
    t = Texto(Fuente("bd", "", "sql", texto))
    cambios = _cursores(regla, t) if regla.id == "PG16-CURSOR-NOMBRE" else _sustituciones(regla, t)
    if not cambios:
        return None
    nuevo, limite = texto, len(texto) + 1
    for i, j, por in sorted(cambios, reverse=True):
        if j > limite:
            return None
        nuevo, limite = nuevo[:i] + por + nuevo[j:], i
    return None if _lineas(regla, Texto(Fuente("bd", "", "sql", nuevo))) else nuevo


def lleva_clave(texto: str) -> bool:
    t = Texto(Fuente("bd", "", "sql", texto))
    ver = t.ver("todo")
    return bool(_CLAVE.search(ver)) or any(t.clases[m.start()] == CADENA for m in _CLAVE_EN_CADENA.finditer(ver))


def preparar(res: Resultado, bd: BaseDatos, con_claves: bool = False) -> Arreglos:
    r = Arreglos(res.a)
    textos = {f.lugar: f.texto for f in bd.objetos()}
    firmas = {lugar: (nombre, firma) for lugar, nombre, firma in bd.con.execute(_FIRMAS)}
    atomicas = {f for (f,) in bd.con.execute(ATOMICAS)} if bd.version >= 14 else set()
    hallazgos = [
        h for h in res.hallazgos
        if not h.lugar.startswith(_NO_SON_CODIGO) and h.regla.gravedad != "info" and momento(h, atomicas) != "despues"
    ]  # fmt: skip
    for lugar, grupo in groupby(sorted(hallazgos, key=lambda h: h.lugar), key=lambda h: h.lugar):
        grupo = list(grupo)
        if lugar not in firmas:
            r.pendientes += grupo
            continue
        texto = textos[lugar]
        if not con_claves and lleva_clave(texto):
            r.con_clave.append(lugar)
            r.pendientes += grupo
            continue
        for al_subir in (False, True):
            nuevo, hechas = texto, []
            de_esta = [h for h in grupo if (h.regla.cuando == "a_la_vez") == al_subir]
            for regla, hs in groupby(sorted(de_esta, key=lambda h: h.regla.id), key=lambda h: h.regla):
                hs = list(hs)
                # Si es BEGIN ATOMIC, lo que solo existe en la versión nueva impide subir: no hay un orden que valga.
                posible = not (al_subir and lugar in atomicas) and all(h.confianza != "revisar" and h.linea for h in hs)
                if posible and (corregido := corregir(nuevo, regla)):
                    nuevo = corregido
                    hechas.append(regla)
                else:
                    r.pendientes += hs
            if hechas:
                r.migraciones.append(Migracion(lugar, *firmas[lugar], texto, nuevo, al_subir, hechas))
                texto = nuevo
    r.migraciones.sort(key=lambda m: m.al_subir)
    return r


def _huella(texto: str) -> str:
    cuerpo = _CUERPO.search(texto)
    return md5((cuerpo[2] if cuerpo else "").encode(), usedforsecurity=False).hexdigest()


def _php(m: Migracion, carpeta: str, conexion: str | None) -> str:
    def cadena(x: str) -> str:
        return "'" + x.replace("\\", "\\\\").replace("'", "\\'") + "'"

    motivos = "\n".join(f" * - {r.titulo.replace('*/', '* /')}" for r in m.reglas)
    propiedad = f"    protected $connection = {cadena(conexion)};\n\n" if conexion else ""
    aviso = f"{m.lugar} ha cambiado desde que se generó esta migración. Vuelve a ejecutar «pgsalto arreglar»."
    return f"""<?php

use Illuminate\\Database\\Migrations\\Migration;
use Illuminate\\Support\\Facades\\DB;

/**
 * Corrige {m.lugar.replace("*/", "* /")}
{motivos}
 */
return new class extends Migration
{{
{propiedad}    public function up(): void
    {{
        $bd = DB::connection($this->getConnection());

        // No pisa la función si alguien la ha cambiado en este servidor.
        $actual = $bd->selectOne(
            "select md5(convert_to(prosrc, 'UTF8')) as huella from pg_proc where oid = to_regprocedure(?)",
            [{cadena(m.firma)}]
        );
        if ($actual && ! in_array($actual->huella, ['{_huella(m.viejo)}', '{_huella(m.nuevo)}'], true)) {{
            throw new RuntimeException({cadena(aviso)});
        }}

        $bd->unprepared(file_get_contents(database_path('pgsalto/{carpeta}/new.sql')));
    }}

    public function down(): void
    {{
        DB::connection($this->getConnection())
            ->unprepared(file_get_contents(database_path('pgsalto/{carpeta}/old.sql')));
    }}
}};
"""


def _revisar(r: Arreglos) -> str:
    t = ["# Pendiente de revisar a mano", "", "pgsalto no lo ha cambiado porque hay que decidir cómo.", ""]
    for lugar, hs in groupby(sorted(r.pendientes, key=lambda h: h.lugar), key=lambda h: h.lugar):
        t += [f"## {lugar}", ""]
        for h in hs:
            donde = f"Línea {h.linea}: " if h.linea else ""
            t.append(f"- [ ] {donde}**{h.regla.titulo}**. {h.regla.arreglo}")
            if h.linea and h.fragmento:
                t.append(f"      `{h.fragmento.replace('`', '')}`")
        t.append("")
    return "\n".join(t)


def _corto(nombre: str) -> str:
    plano = unicodedata.normalize("NFKD", nombre).encode("ascii", "ignore").decode().lower()
    return re.sub(r"[^a-z0-9]+", "_", plano).strip("_")[:80] or "funcion"


def _guardar(ruta: Path, texto: str) -> Path:
    ruta.parent.mkdir(parents=True, exist_ok=True)
    ruta.write_text(texto, encoding="utf-8", newline="\n")
    return ruta


def escribir(
    r: Arreglos, repo: Path, framework: str | None = None, conexion: str | None = None, ahora: datetime | None = None
) -> tuple[list[tuple[Migracion, Path]], int, Path | None]:
    """Devuelve las migraciones creadas con su ruta, cuántas ya estaban, y la lista de lo pendiente."""
    if not repo.is_dir():
        raise ErrorPgsalto(f"No existe la carpeta {repo}.")
    framework = framework or ("laravel" if (repo / "artisan").is_file() else "sql")
    if framework == "laravel" and not (repo / "database").is_dir():
        raise ErrorPgsalto(f"{repo} no parece un proyecto Laravel: no tiene la carpeta database.")
    raiz = repo / "database" / "pgsalto" if framework == "laravel" else repo / "pgsalto"
    hechas = {(p.parent / "old.sql").read_bytes() + p.read_bytes() for p in raiz.glob("**/new.sql")}
    momento, creadas, repetidas = ahora or datetime.now(), [], 0
    for m in r.migraciones:
        viejo, nuevo = (f"{x.rstrip()};\n" for x in (m.viejo, m.nuevo))
        if (viejo + nuevo).encode() in hechas:
            repetidas += 1
            continue
        nombre = f"{momento:%Y_%m_%d_%H%M%S}_corregir_{_corto(m.nombre)}" + (f"_pg{r.a}" if m.al_subir else "")
        momento += timedelta(seconds=1)  # Laravel las ordena por la hora del nombre
        if framework == "laravel":
            destino = repo / "database" / "migrations" / (f"al_subir_a_pg{r.a}" if m.al_subir else "")
            carpeta, ruta = raiz / nombre, destino / f"{nombre}.php"
            _guardar(ruta, _php(m, nombre, conexion))
        else:
            carpeta = ruta = raiz / (f"al_subir_a_pg{r.a}" if m.al_subir else "ahora") / nombre
        _guardar(carpeta / "old.sql", viejo)
        _guardar(carpeta / "new.sql", nuevo)
        creadas.append((m, ruta))
    if creadas:
        # Git no debe cambiar los saltos de línea: la migración compara el texto exacto de la función.
        _guardar(raiz / ".gitattributes", "*.sql -text\n")
    lista = _guardar(raiz / "REVISAR.md", _revisar(r)) if r.pendientes else None
    return creadas, repetidas, lista
