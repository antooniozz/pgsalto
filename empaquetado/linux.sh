#!/bin/sh
# Genera dist/pgsalto: un solo archivo, sin Python ni nada que instalar en el servidor.
# Se ejecuta dentro de manylinux2014 (glibc 2.17), para que sirva también en distribuciones antiguas:
#   docker run --rm -v "$PWD":/src:ro -v "$PWD/dist":/dist quay.io/pypa/manylinux2014_x86_64 sh /src/empaquetado/linux.sh
set -eu
export UV_PYTHON_PREFERENCE=only-managed UV_LINK_MODE=copy
/usr/local/bin/python3.12 -m venv /tmp/uv && /tmp/uv/bin/pip install -q uv
mkdir /tmp/obra && cp -r /src/src /src/pyproject.toml /src/README.md /src/empaquetado /tmp/obra && cd /tmp/obra
/tmp/uv/bin/uv venv -q --python 3.13 /tmp/v
/tmp/uv/bin/uv pip install -q --python /tmp/v/bin/python . pyinstaller
/tmp/v/bin/pyinstaller --onefile --clean --log-level WARN --name pgsalto --distpath /dist \
  --collect-data pgsalto --copy-metadata pgsalto --hidden-import psycopg_binary._psycopg --collect-binaries psycopg_binary empaquetado/inicio.py
/dist/pgsalto --version
