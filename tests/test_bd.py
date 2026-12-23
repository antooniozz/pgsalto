"""Pruebas con PostgreSQL real. Necesitan: docker compose up -d"""

import os

import pytest

from pgsalto import informe
from pgsalto.base_datos import BaseDatos
from pgsalto.catalogo import cargar, para_salto
from pgsalto.codigo import leer
from pgsalto.motor import analizar
from pgsalto.seguimiento import Seguimiento

ORIGEN = os.environ.get("PGSALTO_PRUEBA_BD")
SEGUIMIENTO = os.environ.get("PGSALTO_PRUEBA_SEGUIMIENTO")
pytestmark = pytest.mark.skipif(not (ORIGEN and SEGUIMIENTO), reason="faltan PGSALTO_PRUEBA_BD y _SEGUIMIENTO")


@pytest.fixture
def bd():
    with BaseDatos(ORIGEN) as b:
        yield b


def test_ejemplo_completo(bd):
    no_leidos = {}
    res = analizar(para_salto(cargar(), bd.version, 18), bd.version, 18, leer("ejemplo/laravel", no_leidos), bd)
    encontrados = {(h.regla.id, h.lugar) for h in res.hallazgos}
    assert not no_leidos and not res.no_comprobadas
    assert {
        ("PG15-BACKUP-EXCLUSIVO", "función tienda.copia_seguridad()"),
        ("PG15-NUMEROS-PEGADOS", "función tienda.pedidos_grandes()"),
        ("PG16-CURSOR-NOMBRE", "función tienda.abrir_pedidos()"),
        ("PG17-SEARCH-PATH", "función tienda.clave_busqueda(text)"),
        ("PG17-BGWRITER", "vista tienda.salud"),
        ("PG18-FK-RESTRICT-SQLSTATE", "función tienda.borrar_cliente(p_id bigint)"),
        ("PG18-FK-RESTRICT-SQLSTATE", "app/Services/ClienteService.php"),
        ("PG18-UNLOGGED-PARTICIONADA", "tabla tienda.sesiones"),
        ("PG18-UNLOGGED-PARTICIONADA", "database/migrations/2024_01_10_000000_crear_visitas.php"),
        ("PG18-MD5", "rol vendedor"),
    } <= encontrados
    assert not [x for x in encontrados if "borrar_cliente_bien" in x[1]]
    assert ("PG15-BACKUP-EXCLUSIVO", "app/Services/ClienteService.php") not in encontrados
    assert "borrar_cliente" in informe.html(res, "prueba")


def test_todas_las_consultas_funcionan(bd):
    for reglas in para_salto(cargar(), bd.version, 19):
        for c in (*reglas.consultas, *filter(None, [reglas.condicion, reglas.excluir])):
            if bd.version >= c.desde:
                bd.consultar(c)


def test_la_sesion_es_de_solo_lectura(bd):
    with pytest.raises(Exception, match="read-only"):
        bd.con.execute("create table no_debe_existir ()")


def test_seguimiento(tmp_path):
    reglas = para_salto(cargar(), 14, 18)
    archivo, otro = tmp_path / "a.sql", tmp_path / "b.sql"

    def pasar(no_leidos=None):
        res = analizar(reglas, 14, 18, leer(str(tmp_path), {}))
        res.no_leidos = no_leidos or {}
        return res, s.guardar("prueba-automatica", res)

    with Seguimiento(SEGUIMIENTO) as s:
        try:
            archivo.write_text("select pg_start_backup('x');")
            otro.write_text("select chr(-1);")
            res, c = pasar()
            assert c == {"nuevos": 2, "corregidos": 0, "reabiertos": 0}

            chr_ = next(h for h in res.hallazgos if h.lugar == "b.sql")
            s.marcar("prueba-automatica", chr_.huella, "ignorado", "no se usa")
            assert next(h for h in pasar()[0].hallazgos if h.lugar == "b.sql").estado == "ignorado"

            archivo.unlink()
            assert pasar({"a.sql": "sin permiso"})[1]["corregidos"] == 0  # no leído no es corregido
            assert pasar()[1]["corregidos"] == 1
            archivo.write_text("select pg_start_backup('x');")
            assert pasar()[1]["reabiertos"] == 1
            assert s.progreso("prueba-automatica")[0] == {
                "pendiente": 1, "corregido": 0, "ignorado": 1, "falso_positivo": 0,
            }  # fmt: skip
        finally:
            s.con.rollback()
            s.con.execute("delete from pgsalto.proyectos where nombre = 'prueba-automatica'")
            s.con.commit()
