-- Laboratorio v17: venta de entradas para espectáculos ("taquilla").
-- Carga: psql -v ON_ERROR_STOP=1 -U postgres -d laboratorio -f bd.sql
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE SCHEMA taquilla;
CREATE SCHEMA informes;
CREATE EXTENSION btree_gist;

-- ---------------------------------------------------------------- tablas
CREATE TABLE taquilla.recinto (
    id      int PRIMARY KEY,
    nombre  text NOT NULL,
    zona    text NOT NULL,
    aforo   int NOT NULL CHECK (aforo > 0)
);
CREATE TABLE taquilla.evento (
    id          int PRIMARY KEY,
    recinto_id  int NOT NULL REFERENCES taquilla.recinto ON DELETE NO ACTION,
    titulo      text NOT NULL,
    descripcion text,
    ficha       jsonb NOT NULL DEFAULT '{}',
    inicio      timestamptz NOT NULL,
    vendidas    int NOT NULL DEFAULT 0
);
CREATE TABLE taquilla.cliente (
    id     int PRIMARY KEY,
    nombre text NOT NULL,
    email  text UNIQUE
);
CREATE TABLE taquilla.pedido (
    id         int PRIMARY KEY,
    cliente_id int NOT NULL REFERENCES taquilla.cliente ON DELETE RESTRICT,
    estado     text NOT NULL DEFAULT 'pagado',
    total      numeric(10,2) NOT NULL,
    iva        numeric(10,2) GENERATED ALWAYS AS (round(total * 0.21, 2)) STORED
);
CREATE TABLE taquilla."Tarifa" (
    "Codigo" text PRIMARY KEY,
    "Precio" numeric(8,2) NOT NULL
);
CREATE TABLE taquilla.entrada (
    id          int PRIMARY KEY,
    pedido_id   int NOT NULL REFERENCES taquilla.pedido ON DELETE CASCADE,
    evento_id   int NOT NULL REFERENCES taquilla.evento ON DELETE NO ACTION,
    tarifa      text NOT NULL REFERENCES taquilla."Tarifa" ON UPDATE RESTRICT ON DELETE RESTRICT,
    codigo      text NOT NULL
);
CREATE TABLE taquilla.auditoria (id int GENERATED ALWAYS AS IDENTITY, quien text, que text);
CREATE TABLE taquilla.auditoria_interna (quien text, que text);

-- ventas particionadas por mes
CREATE TABLE taquilla.venta (dia date NOT NULL, evento_id int NOT NULL, importe numeric NOT NULL)
    PARTITION BY RANGE (dia);
CREATE TABLE taquilla.venta_2024_01 PARTITION OF taquilla.venta FOR VALUES FROM ('2024-01-01') TO ('2024-02-01');
CREATE TABLE taquilla.venta_2024_02 PARTITION OF taquilla.venta FOR VALUES FROM ('2024-02-01') TO ('2024-03-01');

-- herencia clásica: pases por puerta
CREATE TABLE taquilla.pase (id int, puerta text) WITH (autovacuum_enabled = off);
CREATE TABLE taquilla.pase_norte (lector int) INHERITS (taquilla.pase) WITH (autovacuum_enabled = off);

CREATE TABLE taquilla.incidencia (id int, detalle text NOT NULL);
CREATE TABLE taquilla.incidencia_antigua (origen text) INHERITS (taquilla.incidencia);
ALTER TABLE taquilla.incidencia_antigua ALTER COLUMN detalle DROP NOT NULL;

-- códigos promocionales sin distinguir mayúsculas
CREATE COLLATION taquilla.sin_mayusculas (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE TABLE taquilla.promocion (codigo text COLLATE taquilla.sin_mayusculas PRIMARY KEY, descuento int NOT NULL);
CREATE TABLE taquilla.canje (id int PRIMARY KEY, codigo text REFERENCES taquilla.promocion);
CREATE TABLE taquilla.canje_web (id int PRIMARY KEY, codigo text COLLATE taquilla.sin_mayusculas REFERENCES taquilla.promocion);

-- tornos de acceso
CREATE TABLE taquilla.torno (id int PRIMARY KEY, ip inet NOT NULL, puerta text NOT NULL);
CREATE INDEX torno_ip_gist ON taquilla.torno USING gist (ip);
CREATE TABLE taquilla.torno_red (id int PRIMARY KEY, red inet NOT NULL);
CREATE INDEX torno_red_gist ON taquilla.torno_red USING gist (red inet_ops);

-- métricas propias: los nombres de columna coinciden con los del catálogo a propósito
CREATE TABLE taquilla.metrica_disco (dia date, op_bytes bigint, wal_write bigint, wal_sync bigint, parent text, attcacheoff int);

CREATE TABLE taquilla.reembolso (id int, importe numeric);
CREATE TABLE taquilla.liquidacion (id int, importe numeric);
GRANT USAGE ON SCHEMA taquilla TO pg_monitor;
GRANT INSERT, SELECT ON taquilla.reembolso, taquilla.liquidacion, taquilla.auditoria TO pg_monitor;

-- ---------------------------------------------------------------- datos
INSERT INTO taquilla.recinto VALUES (1,'Teatro Central','Europe/Madrid',800),(2,'Sala Bombay','Asia/Kolkata',300);
INSERT INTO taquilla.evento VALUES
 (1,1,'Noche de zarzuela','We added two extra dates for this evening','{"genero":"zarzuela","edad":null,"minutos":120}','2024-01-15 21:00+01',0),
 (2,2,'Festival de sitar','Bestelde kaarten en lopende voorstellingen','{"genero":"música","edad":12}','2024-02-20 19:00+05:30',0);
INSERT INTO taquilla.cliente VALUES (1,'Lucía Ortega','lucia@example.com'),(2,'Marc Vidal','marc@example.com'),(3,'Sin Pedidos',NULL);
INSERT INTO taquilla.pedido (id,cliente_id,total) VALUES (1,1,60),(2,2,45);
INSERT INTO taquilla."Tarifa" VALUES ('GENERAL',30),('REDUCIDA',15),('LIBRE',0);
INSERT INTO taquilla.entrada VALUES (1,1,1,'GENERAL','ZX-9'),(2,1,1,'GENERAL','AB-3'),(3,2,2,'REDUCIDA','MN-5');
INSERT INTO taquilla.venta VALUES ('2024-01-10',1,60),('2024-02-11',2,45);
INSERT INTO taquilla.pase VALUES (1,'sur');
INSERT INTO taquilla.pase_norte SELECT g,'norte',g%3 FROM generate_series(1,50) g;
INSERT INTO taquilla.incidencia VALUES (1,'lector roto');
INSERT INTO taquilla.incidencia_antigua VALUES (2,NULL,'papel');
INSERT INTO taquilla.promocion VALUES ('VERANO',10);
INSERT INTO taquilla.canje VALUES (1,'VERANO');
INSERT INTO taquilla.canje_web VALUES (1,'verano');
INSERT INTO taquilla.torno VALUES (1,'10.0.0.1','norte'),(2,'10.0.0.2','sur');
INSERT INTO taquilla.torno_red VALUES (1,'10.0.0.0/24');
INSERT INTO taquilla.metrica_disco VALUES ('2024-01-01',8192,10,3,'raiz',-1);

-- ================================================================ claves ajenas
CREATE FUNCTION taquilla.borrar_cliente(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM taquilla.cliente WHERE id = p;
    RETURN 'borrado';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'tiene pedidos';
END $$;

CREATE FUNCTION taquilla.borrar_tarifa(p text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('DELETE FROM %I.%I WHERE %I = $1', 'taquilla', 'Tarifa', 'Codigo') USING p;
    RETURN 'borrada';
EXCEPTION WHEN SQLSTATE '23503' THEN
    RETURN 'tarifa en uso';
END $$;

CREATE FUNCTION taquilla.renombrar_tarifa(p text, nuevo text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    UPDATE taquilla."Tarifa" SET "Codigo" = nuevo WHERE "Codigo" = p;
    RETURN 'renombrada';
EXCEPTION
    WHEN unique_violation THEN RETURN 'ya existe';
    WHEN Foreign_Key_Violation THEN RETURN 'tarifa en uso';
END $$;

CREATE FUNCTION taquilla.codigo_error_cliente(p int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE estado text;
BEGIN
    DELETE FROM taquilla.cliente WHERE id = p;
    RETURN '00000';
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS estado = RETURNED_SQLSTATE;
    RETURN CASE estado WHEN '23503' THEN 'dependencia' ELSE 'desconocido' END;
END $$;

CREATE FUNCTION taquilla.explicar_error_tarifa(p text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM taquilla."Tarifa" WHERE "Codigo" = p;
    RETURN 'ok';
EXCEPTION WHEN integrity_constraint_violation THEN
    IF SQLERRM LIKE '%violates foreign key constraint%' THEN RETURN 'referenciada'; END IF;
    RETURN 'error genérico';
END $$;

CREATE FUNCTION taquilla.borrar_evento(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM taquilla.evento WHERE id = p;
    RETURN 'borrado';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'hay entradas vendidas';
END $$;

CREATE FUNCTION taquilla.borrar_cliente_v2(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM taquilla.cliente WHERE id = p;
    RETURN 'borrado';
EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
    RETURN 'tiene pedidos';
END $$;

CREATE FUNCTION taquilla.borrar_cliente_generico(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM taquilla.cliente WHERE id = p;
    RETURN 'borrado';
EXCEPTION WHEN integrity_constraint_violation THEN  -- toda la clase 23
    RETURN 'no se puede';
END $$;

CREATE FUNCTION taquilla.pedido_huerfano() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO taquilla.pedido (id, cliente_id, total) VALUES (999, 999, 1);
    RETURN 'insertado';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'cliente inexistente';
END $$;

-- ================================================================ disparadores y roles
CREATE FUNCTION taquilla.tg_reembolso() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO taquilla.auditoria (quien, que) VALUES (current_user, 'reembolso');
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER reembolso_auditado AFTER INSERT ON taquilla.reembolso
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION taquilla.tg_reembolso();

CREATE FUNCTION taquilla.quien_reembolsa() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    DELETE FROM taquilla.auditoria WHERE que = 'reembolso';
    SET LOCAL ROLE pg_monitor;
    INSERT INTO taquilla.reembolso VALUES (1, 10);
    RESET ROLE;
    SET CONSTRAINTS ALL IMMEDIATE;
    SELECT quien INTO r FROM taquilla.auditoria WHERE que = 'reembolso';
    RETURN r;
END $$;

CREATE FUNCTION taquilla.tg_liquidacion() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO taquilla.auditoria_interna VALUES ('sistema', 'liquidacion ' || NEW.id);
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER liquidacion_auditada AFTER INSERT ON taquilla.liquidacion
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION taquilla.tg_liquidacion();

CREATE FUNCTION taquilla.liquidar() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    SET LOCAL ROLE pg_monitor;
    INSERT INTO taquilla.liquidacion VALUES (1, 100);
    RESET ROLE;
    SET CONSTRAINTS ALL IMMEDIATE;
    RETURN 'liquidado';
END $$;

-- disparador AFTER normal: se ejecuta al terminar la sentencia, con el mismo rol
CREATE TABLE taquilla.propina (id int);
GRANT INSERT ON taquilla.propina TO pg_monitor;
CREATE FUNCTION taquilla.tg_propina() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO taquilla.auditoria (quien, que) VALUES (current_user, 'propina');
    RETURN NULL;
END $$;
CREATE TRIGGER propina_auditada AFTER INSERT ON taquilla.propina
    FOR EACH ROW EXECUTE FUNCTION taquilla.tg_propina();
CREATE FUNCTION taquilla.quien_da_propina() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    DELETE FROM taquilla.auditoria WHERE que = 'propina';
    SET LOCAL ROLE pg_monitor;
    INSERT INTO taquilla.propina VALUES (1);
    RESET ROLE;
    SELECT quien INTO r FROM taquilla.auditoria WHERE que = 'propina';
    RETURN r;
END $$;

-- RETURNING dentro de disparadores
CREATE TABLE taquilla.linea_venta (evento_id int, vendidas int);
CREATE FUNCTION taquilla.tg_suma_vendidas() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
    UPDATE taquilla.evento e SET vendidas = e.vendidas + NEW.vendidas
     WHERE e.id = NEW.evento_id
    RETURNING new.vendidas INTO v;
    RETURN NEW;
END $$;
CREATE TRIGGER suma_vendidas BEFORE INSERT ON taquilla.linea_venta
    FOR EACH ROW EXECUTE FUNCTION taquilla.tg_suma_vendidas();

CREATE TABLE taquilla.lista_espera (evento_id int, personas int);
CREATE FUNCTION taquilla.tg_lista_espera() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v int;
BEGIN
    UPDATE taquilla.recinto r SET aforo = r.aforo
     WHERE r.id = 1
    RETURNING new.personas INTO v;  -- "personas" solo existe en el registro del disparador
    INSERT INTO taquilla.auditoria (quien, que) VALUES ('espera', v::text);
    RETURN NEW;
END $$;
CREATE TRIGGER lista_espera_b BEFORE INSERT ON taquilla.lista_espera
    FOR EACH ROW EXECUTE FUNCTION taquilla.tg_lista_espera();

-- ================================================================ catálogo y estadísticas
CREATE VIEW informes.v_wal AS
    SELECT wal_records >= 0 AS hay_registros, wal_write, wal_sync FROM pg_stat_wal;

CREATE FUNCTION informes.sincronizaciones_wal() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; col text := 'wal_' || 'sync';
BEGIN
    EXECUTE 'SELECT (' || col || '_time >= 0)::text FROM pg_stat_wal' INTO r;
    RETURN r;
END $$;

CREATE FUNCTION informes.tamano_operacion() RETURNS text LANGUAGE sql AS $$
    SELECT max(OP_BYTES)::text
      FROM "pg_catalog" . /* estadísticas de E/S */ PG_STAT_IO
$$;

CREATE FUNCTION informes.contextos_hijos() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE $q$ SELECT (count(*) > 0)::text
                  FROM pg_backend_memory_contexts
                 WHERE parent -- contexto padre
                       = 'TopMemoryContext' $q$ INTO r;
    RETURN r;
END $$;

CREATE FUNCTION informes.nivel_raiz() RETURNS text LANGUAGE sql AS $$
    SELECT level::text FROM pg_backend_memory_contexts WHERE name = 'TopMemoryContext'
$$;

CREATE FUNCTION informes.desplazamiento_cache(tabla regclass) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT string_agg(a.attcacheoff::text, ',' ORDER BY a.attnum) INTO r
      FROM pg_attribute AS a WHERE a.attrelid = tabla AND a.attnum = 1;
    RETURN r;
END $$;

CREATE FUNCTION informes.foto_wal()
RETURNS TABLE (registros bigint, fpi bigint, bytes numeric, llenos bigint, escrituras bigint,
               sincs bigint, t_escritura float8, t_sinc float8, desde timestamptz)
LANGUAGE plpgsql AS $$ BEGIN RETURN QUERY SELECT * FROM pg_stat_wal; END $$;

CREATE FUNCTION informes.extensiones(p name)
RETURNS TABLE (nombre name, v_defecto text, v_instalada text, comentario text)
LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY SELECT * FROM pg_available_extensions ae WHERE ae.name = p;
END $$;

CREATE FUNCTION informes.resumen_disco() RETURNS text LANGUAGE sql AS $$
    SELECT concat_ws('/', op_bytes, wal_write, wal_sync, parent, attcacheoff) FROM taquilla.metrica_disco
$$;

CREATE FUNCTION informes.wal_segun_version() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    IF current_setting('server_version_num')::int >= 180000 THEN
        EXECUTE 'SELECT (sum(writes) >= 0)::text FROM pg_stat_io WHERE object = ''wal''' INTO r;
    ELSE
        EXECUTE 'SELECT (wal_write >= 0)::text FROM pg_stat_wal' INTO r;
    END IF;
    RETURN r;
END $$;

CREATE FUNCTION informes.puntos_control() RETURNS text LANGUAGE sql AS $$
    -- antes: SELECT checkpoints_timed, buffers_backend FROM pg_stat_bgwriter
    SELECT (num_timed + num_requested >= 0)::text FROM pg_stat_checkpointer
$$;

CREATE FUNCTION informes.registros_wal() RETURNS text LANGUAGE sql AS $$
    /* wal_write y wal_sync de pg_stat_wal ya no se consultan aquí */
    SELECT (wal_records >= 0)::text FROM pg_stat_wal
$$;

CREATE FUNCTION informes.ayuda_memoria() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN 'La columna parent de pg_backend_memory_contexts y op_bytes de pg_stat_io indican...';
END $$;

-- ================================================================ permisos
CREATE FUNCTION taquilla.conceder_reglas(tabla text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('GRANT %s ON taquilla.%I TO pg_monitor', 'rule', tabla);
    RETURN 'concedido';
END $$;
CREATE FUNCTION taquilla.puede(priv text) RETURNS text LANGUAGE sql AS $$
    SELECT has_table_privilege('pg_monitor', 'taquilla.reembolso', priv)::text
$$;
CREATE FUNCTION taquilla.matriz_permisos() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(p || '=' || taquilla.puede(p), ' ' ORDER BY o)
      FROM unnest(ARRAY['SELECT','INSERT','RULE','TRIGGER']) WITH ORDINALITY AS t(p, o)
$$;
CREATE FUNCTION taquilla.conceder_lectura(tabla text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    -- no confundir con GRANT RULE, que se retiró
    EXECUTE format('GRANT %s ON taquilla.%I TO pg_monitor', 'select', tabla);
    RETURN 'concedido';
END $$;

-- ================================================================ DDL dinámico y restricciones
CREATE FUNCTION taquilla.crear_carga_particionada() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE 'CREATE ' || 'UNLOGGED' || E'\n TABLE taquilla.carga_tmp (dia date) PARTITION  BY RANGE (dia)';
    DROP TABLE taquilla.carga_tmp;
    RETURN 'ok';
END $$;
CREATE FUNCTION taquilla.crear_carga_simple() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE 'CREATE UNLOGGED TABLE taquilla.carga_simple (dia date)';
    DROP TABLE taquilla.carga_simple;
    RETURN 'ok';
END $$;

CREATE FUNCTION informes.describir_restricciones(tabla regclass) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c record; r text := '';
BEGIN
    FOR c IN SELECT contype FROM pg_constraint WHERE conrelid = tabla ORDER BY contype LOOP
        CASE c.contype
            WHEN 'c' THEN r := r || 'check ';
            WHEN 'f' THEN r := r || 'ajena ';
            WHEN 'p' THEN r := r || 'primaria ';
            WHEN 'u' THEN r := r || 'unica ';
        END CASE;
    END LOOP;
    RETURN trim(r);
END $$;
CREATE FUNCTION informes.describir_claves(tabla regclass) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(CASE contype WHEN 'p' THEN 'primaria' WHEN 'f' THEN 'ajena' ELSE 'otra' END, ' ' ORDER BY contype)
      FROM pg_constraint WHERE conrelid = tabla AND contype IN ('p', 'f')
$$;
CREATE FUNCTION informes.contar_restricciones(tabla regclass) RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM pg_constraint WHERE conrelid = tabla
$$;
CREATE FUNCTION informes.no_nulos_automaticos(tabla text) RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM information_schema.table_constraints
     WHERE table_schema = 'taquilla' AND table_name = tabla AND constraint_name ~ '^\d+_\d+_\d+_not_null$'
$$;

CREATE FUNCTION taquilla.relajar_copia() RETURNS text LANGUAGE plpgsql AS $$
DECLARE c record; r text;
BEGIN
    CREATE TEMP TABLE copia (a int NOT NULL CHECK (a > 0), b text NOT NULL);
    FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = 'pg_temp.copia'::regclass LOOP
        EXECUTE format('ALTER TABLE copia DROP CONSTRAINT %I', c.conname);
    END LOOP;
    SELECT string_agg(attname || ':' || attnotnull, ',' ORDER BY attnum) INTO r
      FROM pg_attribute WHERE attrelid = 'pg_temp.copia'::regclass AND attnum > 0;
    DROP TABLE copia;
    RETURN r;
END $$;
CREATE FUNCTION taquilla.relajar_copia_con_clave() RETURNS text LANGUAGE plpgsql AS $$
DECLARE c record;
BEGIN
    CREATE TEMP TABLE copia_pk (id int PRIMARY KEY, a int CHECK (a > 0));
    FOR c IN SELECT conname FROM pg_constraint
              WHERE conrelid = 'pg_temp.copia_pk'::regclass AND contype <> 'p' LOOP
        EXECUTE 'ALTER TABLE copia_pk DROP CONSTRAINT ' || quote_ident(c.conname);
    END LOOP;
    DROP TABLE copia_pk;
    RETURN 'ok';
END $$;
CREATE FUNCTION taquilla.heredera_con_nulos() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    CREATE TEMP TABLE madre (x int NOT NULL);
    CREATE TEMP TABLE hija () INHERITS (madre);
    EXECUTE 'ALTER TABLE hija ALTER x DROP NOT NULL';
    DROP TABLE hija, madre;
    RETURN 'ok';
END $$;

-- ================================================================ EXPLAIN, ANALYZE, COPY
CREATE FUNCTION informes.filas_reales(consulta text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j json; n int;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF, FORMAT JSON) ' || consulta INTO j;
    n := (j -> 0 -> 'Plan' ->> 'Actual Rows')::int;
    RETURN n::text;
END $$;
CREATE FUNCTION informes.filas_reales_texto(consulta text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE l text;
BEGIN
    FOR l IN EXECUTE 'explain (analyze, costs off, timing off, summary off) ' || consulta LOOP
        RETURN coalesce(substring(l FROM 'rows=(\d+) loops'), 'no encontrado');
    END LOOP;
END $$;
CREATE FUNCTION informes.filas_reales_num(consulta text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF, FORMAT JSON) ' || consulta INTO j;
    RETURN round((j -> 0 -> 'Plan' ->> 'Actual Rows')::numeric)::text;
END $$;

CREATE FUNCTION informes.analizar_pases() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    ANALYZE taquilla.pase;
    RETURN (SELECT reltuples::int::text FROM pg_class WHERE oid = 'taquilla.pase_norte'::regclass);
END $$;

CREATE FUNCTION taquilla.importar_codigos() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE importados (linea text);
    EXECUTE $c$COPY importados FROM PROGRAM 'printf "A1\n\\\\.\nB2\n"' WITH (FORMAT csv)$c$;
    SELECT count(*) INTO n FROM importados;
    DROP TABLE importados;
    RETURN n::text;
END $$;
CREATE FUNCTION taquilla.importar_codigos_texto() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE importados_t (linea text);
    EXECUTE $c$COPY importados_t FROM PROGRAM 'printf "A1\n\\\\.\n"' WITH (FORMAT text)$c$;
    SELECT count(*) INTO n FROM importados_t;
    DROP TABLE importados_t;
    RETURN n::text;
END $$;
CREATE FUNCTION taquilla.importar_filtrando() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE filtrados (linea text);
    EXECUTE $c$COPY filtrados FROM PROGRAM 'echo A1'
               WHERE linea <> '' AND filtrados.tableoid IS NOT NULL$c$;
    SELECT count(*) INTO n FROM filtrados;
    DROP TABLE filtrados;
    RETURN n::text;
END $$;

-- ================================================================ JSON y XML
CREATE FUNCTION taquilla.edad_minima(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT coalesce((ficha -> 'edad')::int, 0)::text FROM taquilla.evento WHERE id = p);
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'sin dato';
END $$;
CREATE FUNCTION taquilla.edad_minima_texto(p int) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce((ficha ->> 'edad')::int, 0)::text FROM taquilla.evento WHERE id = p
$$;
CREATE FUNCTION taquilla.ficha_limpia(p int) RETURNS text LANGUAGE sql AS $$
    SELECT jsonb_strip_nulls(ficha)::text FROM taquilla.evento WHERE id = p
$$;
CREATE FUNCTION informes.firma_limpiador() RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(to_regprocedure('jsonb_strip_nulls(jsonb)')::text, 'no disponible')
$$;
CREATE FUNCTION informes.volatilidad_limpiador() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT provolatile::text FROM pg_proc WHERE oid = ('json_strip_nulls' || '(json)')::regprocedure);
END $$;
CREATE FUNCTION taquilla.entradas_json(p int) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(JSON_ARRAY(SELECT codigo FROM taquilla.entrada WHERE pedido_id = p ORDER BY codigo)::text, 'nada')
$$;
CREATE FUNCTION taquilla.entradas_json_seguro(p int) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(JSON_ARRAY(SELECT codigo FROM taquilla.entrada WHERE pedido_id = p ORDER BY codigo)::text, '[]')
$$;
CREATE FUNCTION taquilla.validar_ruta(ruta text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM xpath(ruta, '<evento/>'::xml);
    RETURN 'válida';
EXCEPTION WHEN internal_error THEN
    RETURN 'ruta incorrecta';
END $$;
CREATE FUNCTION taquilla.validar_xml(doc text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM doc::xml;
    RETURN 'válido';
EXCEPTION WHEN invalid_xml_content THEN
    RETURN 'xml incorrecto';
END $$;

-- ================================================================ fechas
CREATE FUNCTION taquilla.inicio_en_bombay(t text) RETURNS text LANGUAGE plpgsql
SET timezone = 'Asia/Kolkata' AS $$
BEGIN
    RETURN to_char((t || ' IST')::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI');
END $$;
CREATE FUNCTION taquilla.inicio_en_manila(t text) RETURNS text LANGUAGE sql
SET timezone TO 'Asia/Manila' AS $$
    SELECT extract(epoch FROM to_timestamp(t || ' PST', 'YYYY-MM-DD HH24:MI TZ'))::bigint::text
$$;
CREATE FUNCTION taquilla.inicio_en_bombay_v2(t text) RETURNS text LANGUAGE sql
SET timezone = 'Asia/Kolkata' AS $$
    SELECT to_char((t || ' Asia/Kolkata')::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI')
$$;
CREATE FUNCTION taquilla.trimestre_retraso(i interval) RETURNS text LANGUAGE sql AS $$
    SELECT extract(quarter FROM i)::text
$$;
CREATE FUNCTION taquilla.trimestre_fecha(d date) RETURNS text LANGUAGE sql AS $$
    SELECT extract(QUARTER FROM d)::text
$$;
CREATE FUNCTION taquilla.semanas(i interval) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN extract(week FROM i)::text;
EXCEPTION WHEN feature_not_supported THEN
    RETURN (extract(day FROM i) / 7.0)::numeric(6,1)::text;
END $$;

-- ================================================================ funciones propias con nombre "popular"
CREATE FUNCTION taquilla.array_sort(anyarray) RETURNS anyarray LANGUAGE sql IMMUTABLE AS $$
    -- ordena de mayor a menor
    SELECT array_agg(x ORDER BY x DESC) FROM unnest($1) AS x
$$;
CREATE FUNCTION taquilla.uuidv7() RETURNS uuid LANGUAGE sql AS $$
    SELECT '00000000-0000-7000-8000-000000000001'::uuid
$$;
CREATE FUNCTION taquilla.casefold(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT translate(lower($1), 'áéíóú', 'aeiou')
$$;
CREATE FUNCTION taquilla.gamma(numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN $1 >= 30 THEN 'gama alta' ELSE 'gama baja' END
$$;
CREATE FUNCTION taquilla.crc32(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT left(md5($1), 8)
$$;
CREATE FUNCTION taquilla.error_on_null(anyelement) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce($1::text, 'NULO')
$$;

CREATE FUNCTION taquilla.codigos_ordenados() RETURNS text LANGUAGE plpgsql
SET search_path = taquilla, public AS $$
BEGIN
    RETURN (SELECT array_sort(array_agg(codigo))::text FROM entrada);
END $$;
CREATE FUNCTION taquilla.nuevo_id() RETURNS text LANGUAGE plpgsql SET search_path = taquilla AS $$
BEGIN RETURN uuidv7()::text; END $$;
CREATE FUNCTION taquilla.clave_busqueda(t text) RETURNS text LANGUAGE sql SET search_path = taquilla AS $$
    SELECT CaseFold(t)
$$;
CREATE FUNCTION taquilla.gama_precio(p int) RETURNS text LANGUAGE sql SET search_path = taquilla AS $$
    SELECT gamma(p)::text
$$;
CREATE FUNCTION taquilla.mostrar_email(p int) RETURNS text LANGUAGE sql SET search_path = taquilla AS $$
    SELECT error_on_null(email) FROM cliente WHERE id = p
$$;
CREATE FUNCTION taquilla.gama_tarifa(p text) RETURNS text LANGUAGE sql SET search_path = taquilla AS $$
    SELECT gamma("Precio") FROM "Tarifa" WHERE "Codigo" = p
$$;
CREATE FUNCTION taquilla.huella(t text) RETURNS text LANGUAGE sql SET search_path = taquilla AS $$
    SELECT crc32(t)
$$;
CREATE FUNCTION taquilla.codigos_ordenados_v2() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT taquilla.array_sort(array_agg(codigo))::text FROM taquilla.entrada);
END $$;
SET search_path = taquilla, public;
CREATE VIEW informes.v_titulos_normalizados AS SELECT id, casefold(titulo) AS clave FROM evento;
RESET search_path;
CREATE INDEX evento_titulo_norm ON taquilla.evento (taquilla.casefold(titulo));

-- ================================================================ texto y colaciones
CREATE FUNCTION taquilla.buscar_promocion(patron text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN (SELECT count(*)::text FROM taquilla.promocion WHERE codigo LIKE patron);
EXCEPTION WHEN feature_not_supported THEN
    RETURN 'búsqueda no disponible';
END $$;
CREATE FUNCTION taquilla.buscar_promocion_c(patron text) RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM taquilla.promocion WHERE codigo COLLATE "C" LIKE patron
$$;
CREATE FUNCTION taquilla.lexemas_ingles(p int) RETURNS text LANGUAGE sql AS $$
    SELECT to_tsvector('english', descripcion)::text FROM taquilla.evento WHERE id = p
$$;
CREATE FUNCTION taquilla.lexemas_holandes(p int) RETURNS text LANGUAGE sql AS $$
    SELECT to_tsvector('pg_catalog.dutch'::regconfig, descripcion)::text FROM taquilla.evento WHERE id = p
$$;
CREATE INDEX evento_desc_simple ON taquilla.evento USING gin (to_tsvector('simple', coalesce(descripcion, '')));
CREATE FUNCTION taquilla.lexemas_simples(p int) RETURNS text LANGUAGE sql AS $$
    SELECT to_tsvector('simple', descripcion)::text FROM taquilla.evento WHERE id = p
$$;

-- ================================================================ parámetros del servidor
CREATE FUNCTION taquilla.escapar_ruta(t text) RETURNS text LANGUAGE sql
SET escape_string_warning = off AS $$ SELECT replace(t, '\', '/') $$;
CREATE FUNCTION taquilla.silenciar_avisos() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN set_config('escape_string_' || 'warning', 'off', true);
END $$;
CREATE FUNCTION taquilla.literal_antiguo() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SET LOCAL client_min_messages = error;
    EXECUTE format('SET LOCAL %I TO off', 'standard_conforming_' || 'strings');
    EXECUTE 'SELECT length(''a\\b'')::text' INTO r;
    SET LOCAL standard_conforming_strings TO on;
    RETURN r;
END $$;
CREATE FUNCTION taquilla.literal_moderno() RETURNS text LANGUAGE sql
SET standard_conforming_strings = on AS $$ SELECT length('a\\b')::text $$;
CREATE FUNCTION informes.ajuste(p text) RETURNS text LANGUAGE sql AS $$ SELECT current_setting(p) $$;
CREATE FUNCTION informes.lecturas_anticipadas() RETURNS text LANGUAGE sql AS $$
    SELECT CASE WHEN current_setting('effective_io_concurrency')::int > 1 THEN 'ssd' ELSE 'disco' END
$$;
CREATE FUNCTION informes.usa_jit() RETURNS text LANGUAGE plpgsql AS $$
BEGIN RETURN informes.ajuste('jit'); END $$;
CREATE FUNCTION informes.metodo_compresion() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    CREATE TEMP TABLE folleto (cuerpo text);
    INSERT INTO folleto VALUES (repeat('programa de mano ', 3000));
    SELECT pg_column_compression(cuerpo) INTO r FROM folleto;
    DROP TABLE folleto;
    RETURN r;
END $$;
CREATE FUNCTION informes.curva_ssl() RETURNS text LANGUAGE sql AS $$
    SELECT (current_setting('ssl_ecdh_curve') LIKE '%prime256v1%')::text  -- nombre antiguo, sigue siendo un alias
$$;
CREATE FUNCTION informes.esperas_de_bufer() RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM pg_wait_events WHERE type = 'BufferPin'
$$;
CREATE FUNCTION informes.numero_codificacion() RETURNS text LANGUAGE sql AS $$
    SELECT pg_char_to_encoding('mule_internal')::text
$$;
CREATE FUNCTION informes.a_mule(t text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN encode(convert(convert_to(t, 'LATIN1'), 'LATIN1', 'MULE' || '_INTERNAL'), 'hex');
END $$;

-- ================================================================ alias y palabras
CREATE FUNCTION informes.total_respetado() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SELECT t.respect::text INTO r FROM (SELECT count(*) respect FROM taquilla.entrada) t;
    RETURN r;
END $$;
CREATE FUNCTION informes.total_respetado_as() RETURNS text LANGUAGE plpgsql AS $$
DECLARE ignore int := 1; r text;
BEGIN
    SELECT (t.respect + ignore)::text INTO r FROM (SELECT count(*) AS respect FROM taquilla.entrada) t;
    RETURN r;
END $$;

-- ================================================================ informes
CREATE MATERIALIZED VIEW informes.mv_ventas AS
    SELECT date_trunc('month', dia)::date AS mes, sum(importe) AS total FROM taquilla.venta GROUP BY 1;
CREATE UNIQUE INDEX mv_ventas_mes ON informes.mv_ventas (mes);
CREATE VIEW informes.v_pedidos AS
    SELECT p.id, c.nombre, p.total, p.iva FROM taquilla.pedido p JOIN taquilla.cliente c ON c.id = p.cliente_id;
CREATE PROCEDURE informes.refrescar() LANGUAGE plpgsql AS $$
BEGIN REFRESH MATERIALIZED VIEW informes.mv_ventas; END $$;
