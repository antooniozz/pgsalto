"""Lee los archivos de un proyecto."""

from __future__ import annotations

import os
from collections.abc import Iterator
from pathlib import Path

from .modelos import ErrorPgsalto, Fuente

EXTENSIONES = {
    ".sql": "sql", ".psql": "sql", ".pgsql": "sql", ".plpgsql": "sql",
    ".php": "php", ".java": "java", ".kt": "java", ".py": "python",
    ".js": "js", ".ts": "js", ".mjs": "js", ".jsx": "js", ".tsx": "js",
    ".go": "go", ".cs": "csharp", ".xml": "xml",
    ".sh": "shell", ".bash": "shell", ".ps1": "shell", ".bat": "shell", ".yml": "shell", ".yaml": "shell",
    ".conf": "conf",
}  # fmt: skip
IGNORAR = {
    ".git", ".idea", ".venv", "venv", "vendor", "node_modules", "dist", "build", "target",
    "__pycache__", "storage", ".next", "coverage",
}  # fmt: skip
MAXIMO = 2_000_000


def leer(raiz: str, no_leidos: dict[str, str]) -> Iterator[Fuente]:
    base = Path(raiz).resolve()
    if not base.is_dir():
        raise ErrorPgsalto(f"No existe la carpeta {raiz}")
    if os.name == "nt" and not str(base).startswith("\\\\"):
        base = Path("\\\\?\\" + str(base))  # sin esto, Windows no abre rutas de más de 260 caracteres
    for carpeta, subcarpetas, nombres in os.walk(base):
        subcarpetas[:] = sorted(s for s in subcarpetas if s not in IGNORAR)
        for nombre in sorted(nombres):
            ruta = Path(carpeta, nombre)
            if nombre.endswith(".blade.php"):
                continue
            lenguaje = "shell" if nombre.startswith("Dockerfile") else EXTENSIONES.get(ruta.suffix.lower())
            if not lenguaje:
                continue
            lugar = ruta.relative_to(base).as_posix()
            try:
                if ruta.stat().st_size > MAXIMO:
                    no_leidos[lugar] = "supera 2 MB"
                    continue
                texto = ruta.read_bytes().decode("utf-8-sig", errors="replace")
            except OSError as e:
                no_leidos[lugar] = e.strerror or "error al leer"
                continue
            yield Fuente("codigo", lugar, lenguaje, texto)
