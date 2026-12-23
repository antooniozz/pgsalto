from pathlib import Path

import pytest
import yaml

from pgsalto.catalogo import cargar, para_salto
from pgsalto.modelos import ErrorPgsalto, Fuente
from pgsalto.motor import analizar

CATALOGO = cargar()
REGLAS = {r.id: r for rs in CATALOGO.values() for r in rs}
CASOS = yaml.safe_load((Path(__file__).parent / "casos.yaml").read_text(encoding="utf-8"))
# Número de incompatibilidades de la sección "Migration to Version N" de las notas oficiales.
OFICIALES = {14: 27, 15: 31, 16: 13, 17: 17, 18: 12, 19: 22}


def buscar(regla_id, texto, lenguaje="sql"):
    return analizar([REGLAS[regla_id]], 13, 19, [Fuente("codigo", "x", lenguaje, texto)]).hallazgos


@pytest.mark.parametrize("version", OFICIALES)
def test_el_catalogo_cubre_todas_las_notas_oficiales(version):
    assert sum(not r.extra for r in CATALOGO[version]) == OFICIALES[version]


def test_toda_regla_de_texto_tiene_casos():
    con_patron = {r.id for r in REGLAS.values() if any(p.en != ("sql", "app", "shell", "conf") for p in r.patrones)}
    assert con_patron <= set(CASOS)
    assert set(CASOS) <= set(REGLAS)


@pytest.mark.parametrize(
    ("regla", "texto", "esperado"),
    [(r, t, tipo == "mal") for r, c in CASOS.items() for tipo in ("mal", "bien") for t in c[tipo]],
)
def test_casos(regla, texto, esperado):
    assert bool(buscar(regla, texto, CASOS[regla].get("lenguaje", "sql"))) is esperado


@pytest.mark.parametrize("regla", [r for r in REGLAS.values() if any(c.params for c in r.consultas)], ids=lambda r: r.id)
def test_parametros_eliminados_en_configuracion(regla):
    nombre = next(c.params["nombres"][0] for c in regla.consultas if c.params)
    assert buscar(regla.id, f"{nombre} = 1", "conf")
    assert not buscar(regla.id, f"# {nombre} = 1", "conf")


def _desaparecidos():
    for x in (Path(__file__).parent / "desaparecidos.txt").read_text(encoding="utf-8").splitlines():
        if not x.startswith("#"):
            yield tuple(x.split(" ", 2))


@pytest.mark.parametrize(("version", "tipo", "nombre"), list(_desaparecidos()))
def test_todo_lo_que_desaparece_tiene_regla(version, tipo, nombre):
    if tipo == "columna":
        tabla, columna = nombre.split(".")
        texto = f"select {columna} from {tabla}"
    else:
        texto = {
            "funcion": "select {}(1)", "relacion": "select * from {}", "parametro": "set {} = 1",
            "extension": "create extension {}",
        }[tipo].format(nombre)  # fmt: skip
    v = int(version)
    assert analizar(CATALOGO[v], v - 1, v, [Fuente("codigo", "x", "sql", texto)]).hallazgos


def test_codigo_que_mira_la_version_queda_para_revisar():
    sql = "if current_setting('server_version_num')::int < 180000 then select op_bytes from pg_stat_io; end if;"
    assert buscar("PG18-STAT-IO", sql)[0].confianza == "revisar"


def test_un_salto_junta_las_versiones_intermedias():
    assert {r.version for r in para_salto(CATALOGO, 14, 18)} == {15, 16, 17, 18}
    with pytest.raises(ErrorPgsalto):
        para_salto(CATALOGO, 18, 17)
    with pytest.raises(ErrorPgsalto):
        para_salto(CATALOGO, 18, 99)


@pytest.mark.parametrize(
    ("lenguaje", "texto"),
    [
        ("php", "<?php if ($e->getCode() === '23503') {}"),
        ("php", "<?php DB::statement(<<<SQL\n raise '23503'\nSQL);"),
        ("java", 'if ("23503".equals(e.getSQLState())) {}'),
        ("java", "case FOREIGN_KEY_VIOLATION:"),
        ("python", "except errors.ForeignKeyViolation:"),
        ("js", "if (e.code === '23503') {}"),
    ],
)
def test_fk_en_cada_lenguaje(lenguaje, texto):
    assert buscar("PG18-FK-RESTRICT-SQLSTATE", texto, lenguaje)


@pytest.mark.parametrize(
    ("lenguaje", "texto"),
    [
        ("php", "<?php $x = chr(-1);"),
        ("php", "<?php // 'select chr(-1)'"),
        ("python", "# 'select chr(-1)'"),
        ("java", "/* \"select chr(-1)\" */"),
    ],
)
def test_no_confunde_el_lenguaje_con_sql(lenguaje, texto):
    assert not buscar("PG15-CHR-NEGATIVO", texto, lenguaje)


def test_linea_exacta_y_huella_estable():
    a = buscar("PG15-BACKUP-EXCLUSIVO", "select 1;\nselect pg_start_backup('x');")[0]
    b = buscar("PG15-BACKUP-EXCLUSIVO", "\n\n\nselect  pg_start_backup('x');")[0]
    assert (a.linea, b.linea) == (2, 4)
    assert a.huella == b.huella


def test_una_cadena_sql_baja_la_confianza():
    assert buscar("PG15-BACKUP-EXCLUSIVO", "raise notice 'pg_start_backup'")[0].confianza == "probable"
