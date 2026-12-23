-- Laboratorio v18: gestión de un almacén logístico.
-- Carga: psql -v ON_ERROR_STOP=1 -U postgres -d laboratorio -f bd.sql
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE SCHEMA almacen;
CREATE SCHEMA control;
CREATE EXTENSION btree_gist;

-- ---------------------------------------------------------------- tablas
CREATE TABLE almacen.proveedor (
    id     int PRIMARY KEY,
    nombre text NOT NULL,
    pais   text NOT NULL DEFAULT 'ES'
);
CREATE TABLE almacen.producto (
    id           int PRIMARY KEY,
    proveedor_id int NOT NULL REFERENCES almacen.proveedor ON DELETE RESTRICT,
    nombre       text NOT NULL,
    ficha_en     text,
    ficha_nl     text,
    ficha_de     text,
    precio       numeric(10,2) NOT NULL CONSTRAINT precio_positivo CHECK (precio > 0),
    precio_iva   numeric GENERATED ALWAYS AS (round(precio * 1.21, 2)) VIRTUAL
);
CREATE TABLE almacen.ubicacion (
    id     int PRIMARY KEY,
    pasillo text NOT NULL,
    repack boolean NOT NULL DEFAULT false,   -- hay que reembalar
    wait   int NOT NULL DEFAULT 0,           -- minutos de espera
    lsn    text                              -- "lote sin numerar"
);
CREATE TABLE almacen.existencia (
    producto_id  int NOT NULL REFERENCES almacen.producto ON DELETE NO ACTION,
    ubicacion_id int NOT NULL REFERENCES almacen.ubicacion ON DELETE NO ACTION,
    cantidad     int NOT NULL,
    PRIMARY KEY (producto_id, ubicacion_id)
);
CREATE TABLE almacen.movimiento (
    dia date NOT NULL, producto_id int NOT NULL, cantidad int NOT NULL
) PARTITION BY RANGE (dia);
CREATE TABLE almacen.movimiento_2024 PARTITION OF almacen.movimiento FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');
CREATE TABLE almacen.movimiento_2025 PARTITION OF almacen.movimiento FOR VALUES FROM ('2025-01-01') TO ('2026-01-01');

CREATE TABLE almacen.vehiculo (id int, matricula text NOT NULL);
CREATE TABLE almacen.camion (toneladas numeric) INHERITS (almacen.vehiculo);

CREATE TABLE almacen.registro (quien text, que text);
GRANT USAGE ON SCHEMA almacen TO pg_monitor;
GRANT INSERT, SELECT ON almacen.registro TO pg_monitor;

-- red de lectores de códigos
CREATE TABLE control.lector (id int PRIMARY KEY, ip inet NOT NULL, alta date NOT NULL);
CREATE INDEX lector_ip_alta ON control.lector USING gist (ip, alta);
CREATE TABLE control.subred (id int PRIMARY KEY, red cidr NOT NULL,
    CONSTRAINT subred_sin_repetir EXCLUDE USING gist (red WITH =));
CREATE TABLE control.subred_v2 (id int PRIMARY KEY, red inet NOT NULL,
    CONSTRAINT subred_v2_sin_solape EXCLUDE USING gist (red inet_ops WITH &&));
CREATE TABLE control.turno (operario int, horas tsrange, EXCLUDE USING gist (operario WITH =, horas WITH &&));

-- copia histórica de estadísticas y tabla propia con nombres del catálogo
CREATE TABLE control.historico_conflictos AS SELECT * FROM pg_stat_database_conflicts WITH NO DATA;
CREATE TABLE control.estado_sincronizacion (suscripcion text, sync_error_count bigint, io_workers int, escape_string_warning text);

-- ---------------------------------------------------------------- datos
INSERT INTO almacen.proveedor VALUES (1,'Maderas del Norte','ES'),(2,'Groothandel Jansen','NL'),(3,'Sin Productos','FR');
INSERT INTO almacen.producto (id,proveedor_id,nombre,ficha_en,ficha_nl,ficha_de,precio) VALUES
 (1,1,'Palé de madera','Evening shipping for universities','Bestelde pallets met lopende leveringen','Paketen und Lieferungen',12.50),
 (2,2,'Caja plegable','Plain cardboard box','Kartonnen doos','Karton',1.20);
INSERT INTO almacen.ubicacion VALUES (1,'A',true,5,'L-01'),(2,'B',false,0,NULL);
INSERT INTO almacen.existencia VALUES (1,1,40),(2,2,500);
INSERT INTO almacen.movimiento VALUES ('2024-03-01',1,10),('2025-04-01',2,-5);
INSERT INTO almacen.vehiculo VALUES (1,'1234-BCD');
INSERT INTO almacen.camion VALUES (2,'5678-FGH',12);
INSERT INTO control.lector VALUES (1,'192.168.1.10','2024-01-01'),(2,'192.168.1.11','2024-02-01');
INSERT INTO control.subred VALUES (1,'192.168.1.0/24');
INSERT INTO control.subred_v2 VALUES (1,'10.1.0.0/16');
INSERT INTO control.turno VALUES (1,'[2024-01-01 08:00,2024-01-01 16:00)');
INSERT INTO control.estado_sincronizacion VALUES ('central',0,3,'on');

-- ================================================================ suscripciones y catálogo
CREATE VIEW control.v_errores_suscripcion AS
    SELECT subname, apply_error_count, sync_error_count FROM pg_stat_subscription_stats;

CREATE FUNCTION control.errores_sincronizacion() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE 'SELECT coalesce(sum(s.Sync_Error' || '_Count), 0)::text
               FROM  pg_catalog . pg_stat_subscription_stats /* todas */ s' INTO r;
    RETURN r;
END $$;
CREATE FUNCTION control.errores_aplicacion() RETURNS text LANGUAGE sql AS $$
    -- sync_error_count ya no se suma aquí
    SELECT coalesce(sum(apply_error_count), 0)::text FROM pg_stat_subscription_stats
$$;
CREATE FUNCTION control.errores_segun_version() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; col text;
BEGIN
    col := CASE WHEN current_setting('server_version_num')::int >= 190000
                THEN 'sync_table_error_count' ELSE 'sync_error_count' END;
    EXECUTE format('SELECT coalesce(sum(%I), 0)::text FROM pg_stat_subscription_stats', col) INTO r;
    RETURN r;
END $$;
CREATE FUNCTION control.estado_propio() RETURNS text LANGUAGE sql AS $$
    SELECT concat_ws('/', suscripcion, sync_error_count, io_workers, escape_string_warning)
      FROM control.estado_sincronizacion
$$;

CREATE FUNCTION control.extension_disponible(p name)
RETURNS TABLE (nombre name, por_defecto text, instalada text, comentario text) LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY EXECUTE 'select * from pg_available_extensions where name = $1' USING p;
END $$;
CREATE FUNCTION control.extension_disponible_v2(p name)
RETURNS TABLE (nombre name, por_defecto text) LANGUAGE sql AS $$
    SELECT name, default_version FROM pg_available_extensions WHERE name = p
$$;
CREATE FUNCTION control.version_extension(p name) RETURNS text LANGUAGE plpgsql AS $$
DECLARE fila pg_available_extensions%ROWTYPE;
BEGIN
    SELECT * INTO fila FROM pg_available_extensions WHERE name = p;
    RETURN fila.name;
END $$;
CREATE FUNCTION control.foto_wal()
RETURNS TABLE (registros bigint, fpi bigint, octetos numeric, llenos bigint, desde timestamptz)
LANGUAGE plpgsql AS $$ BEGIN RETURN QUERY SELECT * FROM pg_stat_wal; END $$;
CREATE FUNCTION control.guardar_conflictos() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    TRUNCATE control.historico_conflictos;
    INSERT INTO control.historico_conflictos
    SELECT * FROM pg_stat_database_conflicts WHERE datname = current_database();
    RETURN (SELECT count(*)::text FROM control.historico_conflictos);
END $$;
CREATE FUNCTION control.columnas_pg_stats() RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM pg_attribute WHERE attrelid = 'pg_stats'::regclass AND attnum > 0
$$;

CREATE FUNCTION control.esperas_pin() RETURNS text LANGUAGE sql AS $$
    SELECT count(*)::text FROM pg_wait_events WHERE lower(type) = 'bufferpin'
$$;
CREATE FUNCTION control.describir_espera_contenido() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n text;
BEGIN
    SELECT name INTO STRICT n FROM pg_wait_events WHERE type = 'LWLock' AND name = 'BufferContent';
    RETURN n;
END $$;
CREATE FUNCTION control.describir_espera_bloqueo() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n text;
BEGIN
    -- BufferPin y BufferContent se tratan en otra función
    SELECT name INTO STRICT n FROM pg_wait_events WHERE type = 'Lock' AND name = 'relation';
    RETURN n;
END $$;

-- ================================================================ parámetros
CREATE FUNCTION control.normalizar_ruta(t text) RETURNS text LANGUAGE sql
SET "escape_string_warning" TO 'off' AS $$ SELECT replace(t, '\', '/') $$;
CREATE FUNCTION control.contar_barras(t text) RETURNS text LANGUAGE plpgsql
SET standard_conforming_strings = off AS $$
BEGIN
    RETURN (length(t) - length(replace(t, E'\\', '')))::text;
END $$;
CREATE FUNCTION control.contar_barras_v2(t text) RETURNS text LANGUAGE plpgsql
SET standard_conforming_strings = on AS $$
BEGIN
    RETURN (length(t) - length(replace(t, E'\\', '')))::text;
END $$;
CREATE FUNCTION control.silenciar_escapes() RETURNS text LANGUAGE plpgsql AS $$
DECLARE partes text[] := ARRAY['escape', 'string', 'warning'];
BEGIN
    RETURN set_config(array_to_string(partes, '_'), 'off', true);
END $$;
CREATE FUNCTION control.interpretar_antiguo() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SET LOCAL client_min_messages = error;
    EXECUTE $q$ SET /* compatibilidad con la 9.0 */ LOCAL
                STANDARD_CONFORMING_STRINGS   =   'off' $q$;
    EXECUTE $q$ SELECT length('C:\\datos')::text $q$ INTO r;
    EXECUTE 'SET LOCAL standard_conforming_strings = on';
    RETURN r;
END $$;
CREATE FUNCTION control.trabajadores_es() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE 'SHOW ' || quote_ident('io' || '_workers') INTO r;
    RETURN r;
END $$;
CREATE FUNCTION control.trabajadores_es_num() RETURNS text LANGUAGE sql AS $$
    SELECT (current_setting('io_workers')::int * 2)::text
$$;
CREATE FUNCTION control.trabajadores_es_opcional() RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(current_setting('io_workers', true), 'desconocido')
$$;
CREATE FUNCTION control.metodo_es() RETURNS text LANGUAGE sql AS $$
    SELECT (current_setting('io_method') <> '')::text  -- io_workers se ajusta aparte
$$;
CREATE FUNCTION control.capacidad_bloqueos() RETURNS text LANGUAGE sql AS $$
    SELECT (current_setting('max_locks_per_transaction')::int * 100)::text
$$;
CREATE FUNCTION control.registra_esperas() RETURNS text LANGUAGE sql AS $$
    SELECT setting FROM pg_settings WHERE name = 'log_lock_waits'
$$;
CREATE FUNCTION control.compilacion_jit() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    SHOW jit INTO r;
    RETURN CASE r WHEN 'on' THEN 'compilado' ELSE 'interpretado' END;
END $$;
CREATE FUNCTION control.sin_jit() RETURNS text LANGUAGE sql SET jit = off AS $$ SELECT current_setting('jit') $$;
CREATE FUNCTION control.compresion_defecto() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    CREATE TEMP TABLE albaran (cuerpo text);
    INSERT INTO albaran VALUES (repeat('linea de albaran ', 3000));
    SELECT pg_column_compression(cuerpo) INTO r FROM albaran;
    DROP TABLE albaran;
    RETURN r;
END $$;
CREATE FUNCTION control.compresion_fijada() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    CREATE TEMP TABLE albaran_z (cuerpo text COMPRESSION pglz);
    INSERT INTO albaran_z VALUES (repeat('linea de albaran ', 3000));
    SELECT pg_column_compression(cuerpo) INTO r FROM albaran_z;
    DROP TABLE albaran_z;
    RETURN r;
END $$;

-- ================================================================ codificaciones
CREATE FUNCTION control.a_mule(b bytea) RETURNS text LANGUAGE sql AS $$
    SELECT encode(convert(b, 'KOI8R', 'Mule_Internal'), 'hex')
$$;
CREATE FUNCTION control.codificacion_valida(n text) RETURNS text LANGUAGE sql AS $$
    SELECT CASE WHEN pg_char_to_encoding(n) >= 0 THEN 'valida' ELSE 'desconocida' END
$$;
CREATE FUNCTION control.resumen_codificaciones() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(control.codificacion_valida(x), ',') FROM unnest(ARRAY['utf8', 'mule_internal']) AS x
$$;
CREATE FUNCTION control.cirilico(b bytea) RETURNS text LANGUAGE sql AS $$
    -- KOI8R a WIN1251 directo, sin pasar por MULE_INTERNAL
    SELECT encode(convert(b, 'KOI8R', 'WIN1251'), 'hex')
$$;
CREATE FUNCTION control.codigo_url(t text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN encode(convert_to(t, 'UTF8'), 'base64url');
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN rtrim(translate(encode(convert_to(t, 'UTF8'), 'base64'), '+/', '-_'), '=');
END $$;

-- ================================================================ COPY y DDL dinámico
CREATE FUNCTION almacen.cargar_lote() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE lote (codigo text);
    COPY lote FROM PROGRAM 'echo P-1' WHERE lote.tableoid = 'pg_temp.lote'::regclass;
    SELECT count(*) INTO n FROM lote;
    DROP TABLE lote;
    RETURN n::text;
END $$;
CREATE FUNCTION almacen.cargar_lote_ctid() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE lote_c (codigo text);
    EXECUTE format('COPY %I (codigo) FROM PROGRAM %L WHERE %I IS NOT NULL AND codigo <> %L', 'lote_c', 'echo P-1', 'ctid', '');
    SELECT count(*) INTO n FROM lote_c;
    DROP TABLE lote_c;
    RETURN n::text;
END $$;
CREATE FUNCTION almacen.cargar_lote_filtrado() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
    CREATE TEMP TABLE lote_f (codigo text, "tableoid_origen" oid);
    COPY lote_f FROM PROGRAM 'printf "P-1\t1\nP-2\t2\n"' WHERE tableoid_origen = 1;
    SELECT count(*) INTO n FROM lote_f WHERE lote_f.tableoid IS NOT NULL;
    DROP TABLE lote_f;
    RETURN n::text;
END $$;
CREATE FUNCTION almacen.exportar_movimientos() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    COPY almacen.movimiento TO PROGRAM 'cat > /dev/null';
    RETURN 'directo';
EXCEPTION WHEN wrong_object_type THEN
    COPY (SELECT * FROM almacen.movimiento) TO PROGRAM 'cat > /dev/null';
    RETURN 'con consulta';
END $$;
CREATE FUNCTION almacen.exportar_movimientos_v2() RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
    COPY (SELECT * FROM almacen.movimiento) TO PROGRAM 'cat > /dev/null';
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n::text;
END $$;
CREATE FUNCTION almacen.suspender_control_precio() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    ALTER TABLE almacen.producto ALTER CONSTRAINT precio_positivo NOT ENFORCED;
    ALTER TABLE almacen.producto ALTER CONSTRAINT precio_positivo ENFORCED;
    RETURN 'suspendible';
EXCEPTION WHEN wrong_object_type THEN
    RETURN 'no suspendible';
END $$;
CREATE FUNCTION almacen.compactar() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    CLUSTER almacen.existencia USING existencia_pkey;  -- ahora se recomienda REPACK
    RETURN 'compactado';
END $$;

-- ================================================================ JSON
CREATE FUNCTION almacen.existencias_json(p int) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(json_array /* sin filas */ (
               SELECT cantidad FROM almacen.existencia WHERE producto_id = p ORDER BY 1)::text, 'sin existencias')
$$;
CREATE FUNCTION almacen.avisar_vacio(p int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j jsonb;
BEGIN
    EXECUTE 'SELECT JSON_ARRAY(SELECT dia FROM almacen.movimiento WHERE producto_id = $1 RETURNING jsonb)' INTO j USING p;
    IF j IS NULL THEN RETURN 'reponer'; END IF;
    RETURN 'con movimientos: ' || jsonb_array_length(j);
END $$;
CREATE FUNCTION almacen.existencias_agregadas(p int) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce(JSON_ARRAYAGG(cantidad)::text, 'sin existencias') FROM almacen.existencia WHERE producto_id = p
$$;
CREATE FUNCTION almacen.etiqueta_json(p int) RETURNS text LANGUAGE sql AS $$
    SELECT JSON_ARRAY(id, nombre, NULL)::text FROM almacen.producto WHERE id = p
$$;
CREATE VIEW almacen.v_movimientos_json AS
    SELECT p.id, JSON_ARRAY(SELECT m.cantidad FROM almacen.movimiento m WHERE m.producto_id = p.id AND m.cantidad > 100) AS grandes
      FROM almacen.producto p;

-- ================================================================ alias y palabras clave
CREATE FUNCTION almacen.contar_ignorados() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    SELECT count(*) filter (WHERE cantidad < 100) ignore INTO r FROM almacen.existencia;
    RETURN r.ignore::text;
END $$;
CREATE FUNCTION almacen.contar_respetados() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text; alias text := 'RESPECT';
BEGIN
    EXECUTE 'SELECT max(cantidad)::text ' || alias || ' FROM almacen.existencia' INTO r;
    RETURN r;
END $$;
CREATE FUNCTION almacen.contar_ignorados_as() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record; respect int := 0;
BEGIN
    SELECT count(*) + respect AS ignore INTO r FROM almacen.existencia;
    RETURN r.ignore::text;
END $$;
CREATE FUNCTION almacen.esperas_pasillo() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(concat_ws(':', pasillo, repack, wait, lsn), ' ' ORDER BY id) FROM almacen.ubicacion
$$;
CREATE FUNCTION almacen.anterior_no_nulo() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    -- IGNORE NULLS no existe en esta versión; se emula con un filtro
    RETURN (SELECT max(lsn) FILTER (WHERE lsn IS NOT NULL) FROM almacen.ubicacion);
END $$;

-- ================================================================ funciones propias
CREATE FUNCTION almacen.error_on_null(anyelement) RETURNS text LANGUAGE sql AS $$
    SELECT coalesce($1::text, '(vacío)')
$$;
CREATE FUNCTION almacen.random(date, date) RETURNS date LANGUAGE sql IMMUTABLE AS $$
    -- día de inventario repetible, a mitad del intervalo
    SELECT $1 + ($2 - $1) / 2
$$;
CREATE FUNCTION almacen.tid_block(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT split_part($1, '-', 1) $$;
CREATE FUNCTION almacen.mostrar_lote(p int) RETURNS text LANGUAGE sql SET search_path = almacen AS $$
    SELECT error_on_null(lsn) FROM ubicacion WHERE id = p
$$;
CREATE FUNCTION almacen.dia_inventario() RETURNS text LANGUAGE plpgsql SET search_path = almacen, public AS $$
BEGIN
    RETURN random('1000-01-01'::date, '9000-01-01'::date)::text;
END $$;
CREATE FUNCTION almacen.mostrar_lote_v2(p int) RETURNS text LANGUAGE sql AS $$
    SELECT almacen.error_on_null(lsn) FROM almacen.ubicacion WHERE id = p
$$;
CREATE FUNCTION almacen.bloque_estanteria(c text) RETURNS text LANGUAGE sql SET search_path = almacen AS $$
    SELECT tid_block(c)
$$;

-- ================================================================ búsqueda de texto
CREATE FUNCTION almacen.lexemas(cfg text, p int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    EXECUTE format('SELECT to_tsvector(%L, ficha_%s)::text FROM almacen.producto WHERE id = $1',
                   cfg, CASE cfg WHEN 'dutch' THEN 'nl' WHEN 'german' THEN 'de' ELSE 'en' END) INTO r USING p;
    RETURN r;
END $$;
CREATE FUNCTION almacen.buscar_holandes(t text) RETURNS text LANGUAGE sql AS $$
    SELECT to_tsquery('dutch', t)::text
$$;
CREATE INDEX producto_ficha_en ON almacen.producto USING gin (to_tsvector('english', ficha_en));
CREATE MATERIALIZED VIEW almacen.mv_lexemas_de AS
    SELECT id, to_tsvector('german', ficha_de) AS doc FROM almacen.producto;
CREATE FUNCTION almacen.refrescar_lexemas() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    REFRESH MATERIALIZED VIEW almacen.mv_lexemas_de;
    RETURN (SELECT doc::text FROM almacen.mv_lexemas_de WHERE id = 1);
END $$;
CREATE FUNCTION almacen.lexemas_simples(p int) RETURNS text LANGUAGE sql AS $$
    -- antes se usaba la configuración 'dutch'
    SELECT to_tsvector('simple', ficha_nl)::text FROM almacen.producto WHERE id = p
$$;

-- ================================================================ claves ajenas y disparadores
CREATE FUNCTION almacen.borrar_proveedor(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM almacen.proveedor WHERE id = p;
    RETURN 'borrado';
EXCEPTION WHEN restrict_violation THEN
    RETURN 'tiene productos';
END $$;
CREATE FUNCTION almacen.borrar_ubicacion(p int) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM almacen.ubicacion WHERE id = p;
    RETURN 'borrada';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'ocupada';
END $$;
CREATE TABLE almacen.recepcion (id int, bultos int);
GRANT INSERT ON almacen.recepcion TO pg_monitor;
CREATE FUNCTION almacen.tg_recepcion() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO almacen.registro VALUES (current_user, 'recepcion');
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER recepcion_registrada AFTER INSERT ON almacen.recepcion
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION almacen.tg_recepcion();
CREATE FUNCTION almacen.quien_recibe() RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    DELETE FROM almacen.registro;
    SET LOCAL ROLE pg_monitor;
    INSERT INTO almacen.recepcion VALUES (1, 3);
    RESET ROLE;
    SET CONSTRAINTS ALL IMMEDIATE;
    SELECT quien INTO r FROM almacen.registro;
    RETURN r;
END $$;
CREATE FUNCTION almacen.ajustar_existencia(p int, delta int) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
    UPDATE almacen.existencia SET cantidad = cantidad + delta WHERE producto_id = p
    RETURNING old.cantidad - new.cantidad INTO r;
    RETURN r;
END $$;

-- ================================================================ informes
CREATE VIEW almacen.v_valor AS
    SELECT p.nombre, e.cantidad * p.precio AS valor FROM almacen.existencia e JOIN almacen.producto p ON p.id = e.producto_id;
CREATE MATERIALIZED VIEW almacen.mv_movimientos AS
    SELECT producto_id, sum(cantidad) AS neto FROM almacen.movimiento GROUP BY producto_id;
CREATE PROCEDURE almacen.refrescar() LANGUAGE plpgsql AS $$
BEGIN REFRESH MATERIALIZED VIEW almacen.mv_movimientos; END $$;
