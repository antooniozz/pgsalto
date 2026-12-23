"""Pruebas con PostgreSQL real. Necesitan: docker compose up -d"""

import json
import os

import psycopg
import pytest

from pgsalto import arreglar, informe, plan
from pgsalto.base_datos import BaseDatos, Servidor
from pgsalto.catalogo import cargar, para_salto
from pgsalto.cli import main
from pgsalto.codigo import leer
from pgsalto.motor import analizar, analizar_servidor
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


@pytest.fixture
def servidor(monkeypatch):
    datos = psycopg.conninfo.conninfo_to_dict(ORIGEN)
    monkeypatch.setenv("PGPASSWORD", datos["password"])
    with Servidor(host=datos["host"], port=datos["port"], user=datos["user"]) as s:
        yield s


def test_servidor_completo(servidor):
    reglas = para_salto(cargar(), servidor.version, 18)
    res = analizar_servidor(reglas, 18, servidor)
    lugares = [(h.regla.id, h.lugar) for h in res.hallazgos]
    assert res.bases == ["postgres", "template1", "tienda"] and not res.no_comprobadas
    assert ("PG17-BGWRITER", "tienda » vista tienda.salud") in lugares
    assert lugares.count(("PG18-MD5", "rol vendedor")) == 1  # lo que es del servidor no se repite por base


def test_plan(servidor):
    res = analizar_servidor(para_salto(cargar(), servidor.version, 19), 19, servidor)
    d = plan.leer_datos(servidor, res)
    assert not d.sin_permiso and d.superusuario == "postgres" and ("tienda", "adminpack") in d.extensiones
    assert "tienda » vista tienda.salud" in {s.split(",")[0] for p in plan.crear(res, d)[0].pasos for s in p.sitios}
    # Los ajustes son los de los archivos, no los que pgsalto fija en su propia conexión.
    assert "statement_timeout" not in {n for n, _, _ in d.ajustes} and ("max_connections", "100", True) in d.ajustes


@pytest.fixture
def base_nueva():
    """Crea bases de usar y tirar en el servidor de prueba."""
    creadas = []
    with psycopg.connect(ORIGEN, autocommit=True) as con:

        def crear(nombre, opciones, *ordenes):
            con.execute(f"drop database if exists {nombre}")
            con.execute(f"create database {nombre} {opciones}")
            creadas.append(nombre)
            with psycopg.connect(ORIGEN, dbname=nombre, autocommit=True) as c:
                for o in ordenes:
                    c.execute(o)
            return psycopg.conninfo.make_conninfo(ORIGEN, dbname=nombre)

        yield crear
        for nombre in creadas:
            con.execute(f"drop database {nombre} with (force)")


def test_no_ejecuta_funciones_ajenas(base_nueva):
    dsn = base_nueva(
        "prueba_trampa",
        "",
        "create function public.format(text, name, name) returns text language plpgsql as "
        "$$ begin raise exception 'código ajeno ejecutado'; end $$",
        "create view public.v as select pg_is_in_backup()",
    )
    with BaseDatos(dsn) as b:
        res = analizar(para_salto(cargar(), b.version, 19), b.version, 19, None, b)
    assert ("PG15-BACKUP-EXCLUSIVO", "vista public.v") in {(h.regla.id, h.lugar) for h in res.hallazgos}
    assert not res.no_comprobadas


def test_lee_una_base_sin_codificacion(base_nueva):
    dsn = base_nueva(
        "prueba_ascii",
        "encoding 'SQL_ASCII' lc_collate 'C' lc_ctype 'C' template template0",
        b"create function f() returns text language sql as $$ select pg_is_in_backup()::text || '\xf1' $$",
    )
    with BaseDatos(dsn) as b:
        res = analizar(para_salto(cargar(), b.version, 19), b.version, 19, None, b)
    assert "función public.f()" in {h.lugar for h in res.hallazgos}
    assert not res.no_comprobadas


def test_una_base_que_falla_no_para_a_las_demas(servidor):
    res = analizar_servidor(para_salto(cargar(), servidor.version, 18), 18, servidor, ["tienda", "no_existe"])
    assert res.bases == ["tienda"] and "no_existe" in res.no_comprobadas[0][1]


def test_lee_la_configuracion(servidor):
    archivos = {f.lugar.rsplit("/")[-1] for f in servidor.primera.configuracion()}
    assert {"postgresql.conf", "pg_hba.conf"} <= archivos


def test_orden_con_las_opciones_de_psql(servidor, capsys):
    p = servidor.parametros
    assert main(["analizar", "-h", p["host"], "-p", p["port"], "-U", p["user"], "-d", "tienda", "--json", "-"]) == 0
    salida = capsys.readouterr()
    assert json.loads(salida.out)["hallazgos"] and "Qué hacer" in salida.err


def test_analizar_una_base_no_da_por_corregidas_las_demas(servidor):
    reglas = para_salto(cargar(), servidor.version, 18)
    with Seguimiento(SEGUIMIENTO) as s:
        try:
            s.guardar("prueba-servidor", analizar_servidor(reglas, 18, servidor))
            c = s.guardar("prueba-servidor", analizar_servidor(reglas, 18, servidor, ["postgres"]))
            assert c == {"nuevos": 0, "corregidos": 0, "reabiertos": 0}
        finally:
            s.con.rollback()
            s.con.execute("delete from pgsalto.proyectos where nombre = 'prueba-servidor'")
            s.con.commit()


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


def test_arreglar(base_nueva):
    dsn = base_nueva(
        "arreglos", "",
        "create function sencilla() returns int language plpgsql as 'begin if 1=1and true then return 1; end if; end'",
        "create function a_medias() returns float8 language plpgsql as "
        "'begin if 1=1and true then return (select sum(blk_read_time) from pg_stat_statements); end if; end'",
        "create function dudosa() returns bigint language plpgsql as "
        "'begin return (select checkpoints_timed from pg_stat_bgwriter); end'",
        "create function secreta() returns int language plpgsql as "
        "$$declare password text := 'x1'; begin if 1=1and true then return 1; end if; end$$",
    )  # fmt: skip
    with BaseDatos(dsn) as b:
        r = arreglar.preparar(analizar(para_salto(cargar(), b.version, 19), b.version, 19, None, b), b)
    assert [(m.nombre, m.al_subir) for m in r.migraciones] == [
        ("public_a_medias", False), ("public_sencilla", False), ("public_a_medias", True)
    ]  # fmt: skip
    primera, _, segunda = r.migraciones
    assert segunda.viejo == primera.nuevo and "1=1 and" in segunda.nuevo and "shared_blk_read_time" in segunda.nuevo
    assert r.con_clave == ["función public.secreta()"]
    assert {h.lugar for h in r.pendientes} == {"función public.dudosa()", "función public.secreta()"}
