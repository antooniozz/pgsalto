"""Pruebas de las migraciones que genera «arreglar», sin base de datos."""

from datetime import datetime

import pytest

from pgsalto.arreglar import Arreglos, Migracion, corregir, escribir, lleva_clave
from pgsalto.catalogo import cargar
from pgsalto.modelos import ErrorPgsalto, Hallazgo

REGLAS = {r.id: r for reglas in cargar().values() for r in reglas}


def funcion(cuerpo, cabecera=""):
    inicio = "CREATE OR REPLACE FUNCTION public.f()\n RETURNS text\n LANGUAGE plpgsql\n"
    return f"{inicio}{cabecera}AS $function$ {cuerpo} $function$\n"


@pytest.mark.parametrize(
    "regla, antes, despues",
    [
        ("PG15-NUMEROS-PEGADOS", "x where id=5and b=10or c", "x where id=5 and b=10 or c"),
        ("PG15-CHAR-CONCATENADO", "select c.relname || c.relkind from pg_class c",
         "select c.relname || c.relkind::text from pg_class c"),
        ("PG15-CHAR-CONCATENADO", "select relkind || relname from pg_class", "select relkind::text || relname from pg_class"),
        ("PG17-ICU-LOCALE", "select daticulocale from pg_database", "select datlocale from pg_database"),
        ("PG17-ICU-LOCALE", "execute 'select daticulocale from pg_database'", "execute 'select datlocale from pg_database'"),
        ("PG17-STAT-STATEMENTS", "select sum(blk_read_time) from pg_stat_statements",
         "select sum(shared_blk_read_time) from pg_stat_statements"),
        ("PG18-FK-RESTRICT-SQLSTATE", "exception when unique_violation or foreign_key_violation then null;",
         "exception when unique_violation or foreign_key_violation OR restrict_violation then null;"),
        ("PG18-FK-RESTRICT-SQLSTATE", "exception when sqlstate '23503' then null;",
         "exception when SQLSTATE '23503' OR SQLSTATE '23001' then null;"),
        ("PG18-TIMEZONE-ABBREVS", "select 1 from pg_timezone_abbrevs() z", "select 1 from pg_timezone_abbrevs z"),
        ("PG19-IGNORE-RESPECT", "select count(*) ignore from t", "select count(*) AS ignore from t"),
    ],
)  # fmt: skip
def test_corrige(regla, antes, despues):
    assert corregir(funcion(antes), REGLAS[regla]) == funcion(despues)


@pytest.mark.parametrize(
    "regla, cuerpo",
    [
        # La consulta mezcla las dos vistas, o el nombre sale en el resultado: que lo decida una persona.
        ("PG17-STAT-STATEMENTS", "select s.blk_read_time from pg_stat_statements s, pg_stat_database"),
        ("PG17-STAT-STATEMENTS", "select sum(blk_read_time) as blk_read_time from pg_stat_statements"),
        ("PG17-ICU-LOCALE", "select daticulocale; x := 'falta daticulocale'"),
        ("PG18-FK-RESTRICT-SQLSTATE", "if sqlstate = '23503' then null; end if"),
        ("PG17-CHECKPOINTER", "select checkpoints_timed from pg_stat_bgwriter"),
    ],
)
def test_lo_dudoso_no_lo_toca(regla, cuerpo):
    assert corregir(funcion(cuerpo), REGLAS[regla]) is None


def test_no_toca_comentarios():
    antes = "x -- id=5and\n where id=5and b"
    assert corregir(funcion(antes), REGLAS["PG15-NUMEROS-PEGADOS"]) == funcion("x -- id=5and\n where id=5 and b")


def test_no_cambia_la_firma():
    texto = funcion("select daticulocale from pg_database").replace("RETURNS text", "RETURNS TABLE(daticulocale text)")
    assert corregir(texto, REGLAS["PG17-ICU-LOCALE"]) is None


def test_ajuste_de_la_cabecera():
    regla = REGLAS["PG19-CONFORMING-STRINGS"]
    assert corregir(funcion("begin end", " SET escape_string_warning TO 'off'\n"), regla) == funcion("begin end")
    assert corregir(funcion("begin end", " SET standard_conforming_strings TO 'off'\n"), regla) is None


def test_cursor():
    regla = REGLAS["PG16-CURSOR-NOMBRE"]
    cabecera = "CREATE FUNCTION f()\n RETURNS refcursor\n LANGUAGE plpgsql\nAS $function$ "
    texto = cabecera + "declare Cur cursor for select 1; otro refcursor; begin open otro for select 2; open Cur; $function$"
    assert corregir(texto, regla) == texto.replace("open Cur;", "Cur := 'cur'; OPEN Cur;".replace("OPEN", "open"))


@pytest.mark.parametrize("cuerpo, lleva", [
    ("v_password := 'secreta1';", True), ("dblink('host=a password=secreta1')", True), ("'postgres://u:clave@srv/b'", True),
    ("declare password text := 'x1';", True), ("v_clave constant varchar(20) not null default 'x1';", True),
    ("contraseña := 'x1';", True), ("where clave = 'IVA';", False), ("password text := '';", False),
    ("where password = p_password", False), ("if password = '' then", False), ("-- password = 'x1'", False),
])  # fmt: skip
def test_contrasenas(cuerpo, lleva):
    assert lleva_clave(funcion(cuerpo)) == lleva


def arreglos(al_subir=False):
    viejo, nuevo = funcion("x=5and y -- año"), funcion("x=5 and y -- año")
    m = Migracion("función public.f()", 'public_f"ñ"', "public.f('a')", viejo, nuevo, al_subir, [REGLAS["PG15-NUMEROS-PEGADOS"]])
    pendiente = Hallazgo(REGLAS["PG17-CHECKPOINTER"], "bd", "función public.g()", 3, "select `x`", "segura")
    return Arreglos(19, [m], [pendiente])


def test_laravel(tmp_path):
    (tmp_path / "artisan").touch()
    (tmp_path / "database").mkdir()
    ahora = datetime(2026, 1, 2, 3, 4, 5)
    creadas, _, lista = escribir(arreglos(), tmp_path, conexion="ventas", ahora=ahora)
    nombre = "2026_01_02_030405_corregir_public_f_n"
    assert creadas[0][1] == tmp_path / "database" / "migrations" / f"{nombre}.php"
    php, sql = creadas[0][1].read_text("utf-8"), tmp_path / "database" / "pgsalto" / nombre
    assert "$connection = 'ventas'" in php and "public.f(\\'a\\')" in php and f"pgsalto/{nombre}/new.sql" in php
    assert (sql / "old.sql").read_bytes().endswith("x=5and y -- año $function$;\n".encode())
    assert "x=5 and y" in (sql / "new.sql").read_text("utf-8") and "Línea 3" in lista.read_text("utf-8")
    # Repetirlo no duplica nada.
    assert escribir(arreglos(), tmp_path)[:2] == ([], 1)


def test_las_del_dia_de_la_subida_van_aparte(tmp_path):
    (tmp_path / "artisan").touch()
    (tmp_path / "database").mkdir()
    ((_, ruta),), _, _ = escribir(arreglos(True), tmp_path)
    assert ruta.parent == tmp_path / "database" / "migrations" / "al_subir_a_pg19"


def test_sin_framework(tmp_path):
    ((_, ruta),), _, _ = escribir(arreglos(), tmp_path)
    assert ruta.parent == tmp_path / "pgsalto" / "ahora" and {p.name for p in ruta.iterdir()} == {"old.sql", "new.sql"}
    with pytest.raises(ErrorPgsalto, match="No existe"):
        escribir(arreglos(), tmp_path / "nada")
