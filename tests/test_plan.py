"""Pruebas del plan de subida que no necesitan base de datos."""

import re
import shlex

import pytest

from pgsalto.catalogo import cargar, para_salto
from pgsalto.modelos import Hallazgo, Resultado
from pgsalto.plan import Datos, avisos, crear, html, markdown, momento, resumen

REGLAS = {r.id: r for reglas in cargar().values() for r in reglas}
DEBIAN, REDHAT = "/var/lib/postgresql/14/main", "/var/lib/pgsql/14/data"


def hallazgo(regla, lugar, linea=None, fragmento="", origen="bd"):
    return Hallazgo(REGLAS[regla], origen, lugar, linea, fragmento, "segura")


def plan(*hallazgos, a=19, **datos):
    d = Datos(**{"de": 14, "puerto": 5432, "carpeta": DEBIAN, "bases": [("tienda", 5 * 1024**2)], **datos})
    res = Resultado(d.de, a, list(hallazgos))
    return d, res, crear(res, d)


def ordenes(fases):
    return [o for f in fases for p in f.pasos for o in p.ordenes]


@pytest.mark.parametrize(
    "h, cuando",
    [
        (hallazgo("PG17-BGWRITER", "tienda » vista public.salud", 1), "bloquea"),
        (hallazgo("PG17-BGWRITER", "tienda » vista materializada public.salud", 1), "bloquea"),
        (hallazgo("PG17-BGWRITER", "tienda » función public.atomica()", 3), "bloquea"),
        (hallazgo("PG17-BGWRITER", "tienda » función public.f()", 3), "a_la_vez"),
        (hallazgo("PG17-BGWRITER", "app/vista salud.php", 3, origen="codigo"), "a_la_vez"),
        (hallazgo("PG19-CONFORMING-STRINGS", "función f()", 4, "SET escape_string_warning TO 'off'"), "bloquea"),
        (hallazgo("PG19-CONFORMING-STRINGS", "función f()", 9, "SET escape_string_warning TO 'off';"), "antes"),
        (hallazgo("PG19-CONFORMING-STRINGS", "archivo /etc/postgresql.conf", 9, "escape_string_warning = off"), "antes"),
        (hallazgo("PG14-OPERATOR-PRECEDENCE", "parámetro de rol lector"), "bloquea"),
        (hallazgo("PG17-ADMINPACK", "tienda » extensión adminpack"), "bloquea"),
        (hallazgo("PG17-ADMINPACK", "bd/crear.sql", 2, "create extension adminpack", "codigo"), "antes"),
        (hallazgo("PG18-UNACCENT", "índice x"), "despues"),
    ],
)
def test_momento(h, cuando):
    assert momento(h, {"tienda » función public.atomica()"}) == cuando


def test_dice_si_puede_subir():
    d, res, fases = plan(hallazgo("PG17-ADMINPACK", "tienda » extensión adminpack"))
    assert "Todavía no puede subir: hay un problema" in resumen(d, res, fases) and len(fases[0].pasos) == 1
    d, res, fases = plan(hallazgo("PG17-ADMINPACK", "bd/crear.sql", 2, origen="codigo"))
    assert "No he encontrado nada" in resumen(d, res, fases) and not fases[0].pasos


def test_lo_resuelto_no_sale():
    h = hallazgo("PG17-ADMINPACK", "tienda » extensión adminpack")
    h.estado = "arreglado"
    assert not plan(h)[2][0].pasos


def test_debian():
    _, _, fases = plan(puerto=5544)
    o = ordenes(fases)
    assert "sudo pg_upgradecluster -m upgrade -v 19 14 main" in o
    assert "sudo pg_conftool 14 main set port 5544" in o
    assert any("--check" in x and "-d /etc/postgresql/14/main " in x for x in o)
    assert not any("vacuumdb" in x for x in o)  # ya lo hace pg_upgradecluster


def test_redhat():
    ajustes = [("work_mem", "7MB", True), ("old_snapshot_threshold", "60", False)]
    _, _, fases = plan(carpeta=REDHAT, puerto=5544, superusuario="jefe", sumas=False, segmento=32, ajustes=ajustes)
    o = ordenes(fases)
    initdb = "/usr/pgsql-19/bin/initdb -D /var/lib/pgsql/19/data --no-data-checksums --wal-segsize=32 -U jefe"
    assert f"sudo -iu postgres {initdb}" in o
    assert not any("pg_upgrade" in x and "5544" in x for x in o)  # ahí -p es otra cosa
    assert any("vacuumdb -U jefe -p 5544" in x for x in o)
    (conf,) = [x for x in o if "<<'FIN'" in x]
    assert "\nwork_mem = '7MB'\n# revisar: old_snapshot_threshold = '60'\nFIN" in conf
    titulos = [p.titulo for p in fases[4].pasos]
    assert titulos.index("Copia las reglas de acceso") > titulos.index("Sube los datos")


def test_idioma_y_sumas_en_versiones_antiguas():
    # Hasta la 15 el servidor nuevo tiene que crearse con el mismo idioma; desde la 16 lo pasa pg_upgrade.
    datos = {"carpeta": REDHAT, "codificacion": ("LATIN1", "es_ES", "es_ES")}
    assert "--data-checksums -E LATIN1 --lc-collate=es_ES --lc-ctype=es_ES" in " ".join(ordenes(plan(a=15, **datos)[2]))
    assert "LATIN1" not in " ".join(ordenes(plan(a=16, **datos)[2]))


@pytest.mark.parametrize("de, a, carpeta, volumen", [
    (14, 17, "/var/lib/postgresql/data", "/var/lib/postgresql/data "), (18, 19, "/var/lib/postgresql/18/docker", "/var/lib/postgresql "),
])  # fmt: skip
def test_docker(de, a, carpeta, volumen):
    d, res, fases = plan(de=de, a=a, carpeta=carpeta)
    o = " ".join(ordenes(fases))
    assert f"DATOS_NUEVOS:{volumen}" in o and "vacuumdb" in o and "sudo" not in o and "Docker" in avisos(d, res)[0]


def test_servicio_gestionado():
    _, _, fases = plan(gestionado="Amazon RDS", carpeta="/rdsdbdata/db")
    assert not any(re.search("initdb|pg_upgrade|docker|systemctl", o) for o in ordenes(fases))


def test_extensiones_replicas_y_ranuras():
    _, _, fases = plan(
        extensiones=[("Mi tienda", "hstore"), ("Mi tienda", "postgis")],
        replicas=["nodo2"], ranuras=[("espejo", "physical"), ("cdc", "logical")],
    )  # fmt: skip
    pasos = {p.titulo: p for f in fases for p in f.pasos}
    assert pasos["Consigue estas extensiones para PostgreSQL 19"].sitios == ["postgis"]
    assert pasos["Vuelve a crear las ranuras de replicación"].sitios == ["espejo", "cdc"]
    orden = shlex.split(pasos["Actualiza las extensiones"].ordenes[0])
    assert orden[-4:] == ["-d", "Mi tienda", "-c", 'ALTER EXTENSION "hstore" UPDATE']


@pytest.mark.parametrize("carpeta", [DEBIAN, REDHAT, "/datos/pg", None, "/var/lib/postgresql/data"])
def test_salidas(carpeta):
    d, res, fases = plan(
        hallazgo("PG17-ADMINPACK", "tienda » extensión <b>x</b>"), carpeta=carpeta, ajustes=[("work_mem", "7MB", True)]
    )
    res.manuales = [r for r in para_salto(cargar(), 14, 19) if not r.automatica]
    md, pagina = markdown(res, "srv", d, fases), html(res, "srv", d, fases)
    assert md.count("```shell") * 2 == md.count("```") and "\nFIN\n" in md + "\nFIN\n"
    assert "<b>x</b>" not in pagina and "&lt;b&gt;x" in pagina and "--acento" in pagina
