-- Base de laboratorio para PostgreSQL 15: gestión de una pequeña cadena hotelera.
-- Se carga como superusuario postgres en una base vacía llamada "laboratorio".
SET client_min_messages = warning;

CREATE SCHEMA hotel;
CREATE EXTENSION btree_gist;
CREATE EXTENSION pg_walinspect;
CREATE EXTENSION old_snapshot;

-- ---------------------------------------------------------------- Tablas

CREATE TABLE hotel.hoteles (
    id      int PRIMARY KEY,
    nombre  text NOT NULL,
    ciudad  text NOT NULL,
    zona    text NOT NULL DEFAULT 'Europe/Madrid'
);

CREATE TABLE hotel.habitaciones (
    id        int PRIMARY KEY,
    hotel_id  int NOT NULL REFERENCES hotel.hoteles (id) ON DELETE RESTRICT,
    numero    text NOT NULL,
    plazas    int NOT NULL CHECK (plazas > 0),
    precio    numeric(8,2) NOT NULL,
    servicios int NOT NULL DEFAULT 0
);

CREATE TABLE hotel.clientes (
    id     int PRIMARY KEY,
    nombre text NOT NULL,
    correo text,
    ficha  jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE hotel.reservas (
    id            int PRIMARY KEY,
    habitacion_id int NOT NULL REFERENCES hotel.habitaciones (id),
    cliente_id    int NOT NULL REFERENCES hotel.clientes (id) ON DELETE NO ACTION,
    estancia      daterange NOT NULL,
    estado        text NOT NULL DEFAULT 'confirmada',
    CONSTRAINT reservas_sin_solape
        EXCLUDE USING gist (habitacion_id WITH =, estancia WITH &&)
);

CREATE TABLE hotel.accesos (
    id          int GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    system_user text NOT NULL,
    momento     timestamptz NOT NULL DEFAULT now(),
    detalle     text
);

CREATE TABLE hotel.conexiones_wifi (
    id         int PRIMARY KEY,
    ip         inet NOT NULL,
    cliente_id int REFERENCES hotel.clientes (id)
);
CREATE INDEX conexiones_wifi_ip_idx ON hotel.conexiones_wifi USING gist (ip);

CREATE TABLE hotel.redes_internas (
    id  int PRIMARY KEY,
    red inet NOT NULL
);
CREATE INDEX redes_internas_red_idx ON hotel.redes_internas USING gist (red inet_ops);

-- Clave primaria montada a partir de un índice que ya existía.
CREATE TABLE hotel.tarjetas_llave (
    codigo        text NOT NULL,
    habitacion_id int
);
CREATE UNIQUE INDEX tarjetas_llave_pk ON hotel.tarjetas_llave (codigo) NULLS NOT DISTINCT;
ALTER TABLE hotel.tarjetas_llave ADD CONSTRAINT tarjetas_llave_pk PRIMARY KEY USING INDEX tarjetas_llave_pk;

CREATE TABLE hotel.canales_venta (
    id     int PRIMARY KEY,
    codigo text,
    nombre text NOT NULL
);
CREATE UNIQUE INDEX canales_venta_codigo_uq ON hotel.canales_venta (codigo) NULLS NOT DISTINCT;

-- Cargos: la tabla hija calcula el total, la madre lo recibe a mano.
CREATE TABLE hotel.cargos (
    id    int NOT NULL,
    base  numeric(10,2) NOT NULL,
    total numeric(10,2)
);
CREATE TABLE hotel.cargos_minibar (
    total numeric(10,2) GENERATED ALWAYS AS (base * 1.10) STORED
) INHERITS (hotel.cargos);

CREATE TABLE hotel.facturas (
    id      int NOT NULL,
    fecha   date NOT NULL,
    base    numeric(10,2) NOT NULL,
    importe numeric(10,2) GENERATED ALWAYS AS (base * 1.21) STORED
) PARTITION BY RANGE (fecha);
CREATE TABLE hotel.facturas_2024 PARTITION OF hotel.facturas FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');

-- Copia diaria de estadísticas: mismo nombre que la vista del sistema.
CREATE TABLE hotel.pg_stat_bgwriter (
    dia               date PRIMARY KEY,
    checkpoints_timed bigint NOT NULL,
    checkpoints_req   bigint NOT NULL,
    buffers_backend   bigint NOT NULL
);

CREATE TABLE hotel.opiniones (
    id     int PRIMARY KEY,
    texto  text NOT NULL
);

-- ---------------------------------------------------------------- Datos

INSERT INTO hotel.hoteles VALUES
    (1, 'Gran Hotel Turia', 'Valencia', 'Europe/Madrid'),
    (2, 'Posada del Norte', 'Oviedo', 'Europe/Madrid'),
    (3, 'Hotel Teide', 'La Laguna', 'Atlantic/Canary');
INSERT INTO hotel.habitaciones VALUES
    (1, 1, '101', 2, 90.00, 5), (2, 1, '102', 3, 120.00, 3),
    (3, 2, '1', 2, 60.00, 1), (4, 3, '201', 4, 150.00, 7);
INSERT INTO hotel.clientes VALUES
    (1, 'Lucía Peña', 'lucia@example.com', '{"nombre":"Lucía","descuento":10,"idioma":"es"}'),
    (2, 'Marc Soler', 'marc@example.com', '{"nombre":"Marc","descuento":null}'),
    (3, 'Ana Ruiz', NULL, '{"nombre":"Ana"}');
INSERT INTO hotel.reservas VALUES
    (1, 1, 1, '[2024-05-01,2024-05-04)', 'confirmada'),
    (2, 1, 2, '[2024-05-04,2024-05-06)', 'confirmada'),
    (3, 4, 1, '[2024-06-10,2024-06-20)', 'anulada');
INSERT INTO hotel.accesos (system_user, detalle) VALUES ('recepcion', 'alta de reserva');
INSERT INTO hotel.conexiones_wifi VALUES (1, '10.0.0.15', 1), (2, '10.0.0.27', 2), (3, '192.168.1.4', NULL);
INSERT INTO hotel.redes_internas VALUES (1, '10.0.0.0/24'), (2, '192.168.0.0/16');
INSERT INTO hotel.tarjetas_llave VALUES ('A-1', 1), ('A-2', 2);
INSERT INTO hotel.canales_venta VALUES (1, 'WEB', 'Página web'), (2, NULL, 'Mostrador');
INSERT INTO hotel.cargos VALUES (1, 10, 10);
INSERT INTO hotel.cargos_minibar (id, base) VALUES (2, 20);
INSERT INTO hotel.facturas (id, fecha, base) VALUES (1, '2024-05-04', 270), (2, '2024-05-06', 180);
INSERT INTO hotel.pg_stat_bgwriter VALUES ('2024-05-01', 280, 4, 1200), ('2024-05-02', 281, 9, 900);
INSERT INTO hotel.opiniones VALUES (1, repeat('Muy buen desayuno y personal atento. ', 200));

-- ---------------------------------------------------------------- Funciones de negocio

CREATE FUNCTION hotel.noches(p daterange) RETURNS int
LANGUAGE sql IMMUTABLE AS $$ SELECT upper(p) - lower(p) $$;

CREATE FUNCTION hotel.importe_reserva(p_id int) RETURNS numeric
LANGUAGE sql STABLE AS $$
    SELECT h.precio * hotel.noches(r.estancia)
      FROM hotel.reservas r JOIN hotel.habitaciones h ON h.id = r.habitacion_id
     WHERE r.id = p_id
$$;

CREATE PROCEDURE hotel.anular_reserva(p_id int)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE hotel.reservas SET estado = 'anulada' WHERE id = p_id;
END $$;

CREATE FUNCTION hotel.normalizar_correo() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.correo := lower(trim(NEW.correo));
    RETURN NEW;
END $$;
CREATE TRIGGER clientes_correo BEFORE INSERT OR UPDATE ON hotel.clientes
    FOR EACH ROW EXECUTE FUNCTION hotel.normalizar_correo();

CREATE VIEW hotel.v_ocupacion AS
    SELECT h.id AS habitacion_id, h.numero, count(r.id) AS reservas
      FROM hotel.habitaciones h
      LEFT JOIN hotel.reservas r ON r.habitacion_id = h.id AND r.estado = 'confirmada'
     GROUP BY h.id, h.numero;

-- ---------------------------------------------------------------- Informes y mantenimiento

CREATE FUNCTION hotel.informe_orden_nombres() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_orden text;
BEGIN
    v_orden := current_setting('lc_collate');
    RETURN 'orden:' || (v_orden <> '')::text;
END $$;

CREATE FUNCTION hotel.preparar_sesion_informes() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_param text := 'force_parallel';
BEGIN
    -- Los informes nocturnos no deben repartirse entre procesos.
    EXECUTE 'SET LOCAL ' || v_param || '_mode' || ' = off';
    RETURN 'sesión preparada';
END $$;

CREATE FUNCTION hotel.fecha_desde_pms(p_anio int, p_mes int, p_dia int) RETURNS date
LANGUAGE plpgsql AS $$
BEGIN
    -- El programa antiguo de recepción exporta así las fechas.
    RETURN format('y%sm%sd%s', p_anio, lpad(p_mes::text, 2, '0'), lpad(p_dia::text, 2, '0'))::date;
END $$;

CREATE FUNCTION hotel.primera_salida() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    cur_salidas CURSOR FOR
        SELECT id FROM hotel.reservas ORDER BY upper(estancia), id;
    v_id int;
BEGIN
    OPEN cur_salidas;
    EXECUTE 'FETCH NEXT FROM cur_salidas' INTO v_id;
    CLOSE cur_salidas;
    RETURN v_id::text;
END $$;

CREATE FUNCTION hotel.actividad_wal() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_inicio pg_lsn;
    v_total  bigint;
BEGIN
    SELECT redo_lsn INTO v_inicio FROM pg_control_checkpoint();
    SELECT count(*) INTO v_total
      FROM public . /* desde el último checkpoint */ pg_get_wal_stats_till_end_of_wal (v_inicio);
    RETURN (v_total > 0)::text;
END $$;

CREATE FUNCTION hotel.registrar_acceso(p_usuario text, p_detalle text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_id int;
BEGIN
    INSERT INTO hotel.accesos (system_user, detalle)
    VALUES (p_usuario, p_detalle)
    RETURNING id INTO v_id;
    RETURN (v_id > 0)::text;
END $$;

CREATE FUNCTION hotel.registrar_acceso_seguro(p_usuario text, p_detalle text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_id int;
BEGIN
    INSERT INTO hotel.accesos ("system_user", detalle)
    VALUES (p_usuario, p_detalle)
    RETURNING id INTO v_id;
    RETURN (v_id > 0)::text;
END $$;

CREATE FUNCTION hotel.primer_usuario_acceso() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    SELECT system_user INTO v FROM hotel.accesos ORDER BY id LIMIT 1;
    RETURN coalesce(v, '(desconocido)');
END $$;

CREATE VIEW hotel.v_salud_servidor AS
    SELECT b.checkpoints_timed + b.checkpoints_req AS checkpoints,
           b.buffers_backend AS paginas_backend
      FROM pg_stat_bgwriter b;

CREATE FUNCTION hotel.presion_checkpoints() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    EXECUTE format('SELECT %I FROM %I.%I', 'checkpoints' || '_req', 'pg_catalog', 'pg_stat_bgwriter')
       INTO v;
    RETURN (v >= 0)::text;
END $$;

CREATE FUNCTION hotel.presion_checkpoints_portable() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    IF current_setting('server_version_num')::int >= 170000 THEN
        EXECUTE 'SELECT num_requested FROM pg_stat_checkpointer' INTO v;
    ELSE
        EXECUTE 'SELECT checkpoints_req FROM pg_stat_bgwriter' INTO v;
    END IF;
    RETURN (v >= 0)::text;
END $$;

CREATE FUNCTION hotel.checkpoints_del_dia(p_dia date) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    EXECUTE 'SELECT checkpoints_timed + buffers_backend FROM hotel.pg_stat_bgwriter WHERE dia = $1'
       INTO v USING p_dia;
    RETURN v::text;
END $$;

CREATE FUNCTION hotel.limpiezas_en_curso() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    SELECT coalesce(sum(p . "num_dead_tuples"), 0)
      INTO v
      FROM PG_CATALOG.Pg_Stat_Progress_Vacuum AS p;
    RETURN v::text;
END $$;

-- Atajo propio para leer campos de la ficha del cliente.
CREATE FUNCTION hotel.json_value(p_doc jsonb, p_campo text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT p_doc ->> p_campo $$;

CREATE FUNCTION hotel.saludo_cliente(p_id int) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = hotel, public AS $$
DECLARE
    v text;
BEGIN
    SELECT 'Hola, ' || json_value(ficha, 'nombre') INTO v FROM clientes WHERE id = p_id;
    RETURN v;
END $$;

CREATE FUNCTION hotel.idioma_cliente(p_id int) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    SELECT hotel.json_value(ficha, 'idioma') INTO v FROM hotel.clientes WHERE id = p_id;
    RETURN coalesce(v, 'sin idioma');
END $$;

-- Tarifa media: depende del search_path de quien la llama.
CREATE FUNCTION hotel.tarifa_media(p_hotel int) RETURNS numeric
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT round(avg(precio), 2) FROM habitaciones WHERE hotel_id = p_hotel);
END $$;

CREATE FUNCTION hotel.plazas_totales(p_hotel int) RETURNS bigint
LANGUAGE plpgsql STABLE SET search_path = hotel, pg_temp AS $$
BEGIN
    RETURN (SELECT sum(plazas) FROM habitaciones WHERE hotel_id = p_hotel);
END $$;

CREATE MATERIALIZED VIEW hotel.mv_tarifas AS
    SELECT h.id AS hotel_id, hotel.tarifa_media(h.id) AS media FROM hotel.hoteles h
WITH NO DATA;

CREATE MATERIALIZED VIEW hotel.mv_plazas AS
    SELECT h.id AS hotel_id, hotel.plazas_totales(h.id) AS plazas FROM hotel.hoteles h
WITH NO DATA;
CREATE UNIQUE INDEX mv_plazas_hotel_idx ON hotel.mv_plazas (hotel_id);

CREATE FUNCTION hotel.refrescar_tarifas() RETURNS text
LANGUAGE plpgsql SET search_path = hotel, public AS $$
DECLARE
    v text;
BEGIN
    REFRESH MATERIALIZED VIEW mv_tarifas;
    SELECT string_agg(media::text, ',' ORDER BY hotel_id) INTO v FROM mv_tarifas;
    -- Se deja vacía hasta el siguiente informe.
    REFRESH MATERIALIZED VIEW mv_tarifas WITH NO DATA;
    RETURN v;
END $$;

CREATE FUNCTION hotel.refrescar_plazas() RETURNS text
LANGUAGE plpgsql SET search_path = hotel, public AS $$
BEGIN
    REFRESH MATERIALIZED VIEW mv_plazas;
    RETURN (SELECT string_agg(plazas::text, ',' ORDER BY hotel_id) FROM mv_plazas);
END $$;

CREATE FUNCTION hotel.borrar_hotel(p_id int) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM hotel.hoteles WHERE id = p_id;
    RETURN 'borrado';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'el hotel tiene habitaciones';
END $$;

CREATE FUNCTION hotel.borrar_cliente(p_id int) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM hotel.clientes WHERE id = p_id;
    RETURN 'borrado';
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'el cliente tiene reservas';
END $$;

CREATE FUNCTION hotel.importar_texto_heredado(p_texto text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    -- Los volcados antiguos llevan barras invertidas y llenaban el registro de avisos.
    PERFORM set_config(concat_ws('_', 'escape', 'string', 'warning'), 'off', true);
    RETURN replace(p_texto, '\', '/');
END $$;

CREATE FUNCTION hotel.instantaneas_antiguas() RETURNS text
LANGUAGE sql AS $$
    SELECT (count(*) >= 0)::text FROM public.pg_old_snapshot_time_mapping()
$$;

CREATE FUNCTION hotel.abrir_listado_llegadas() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    c_llegadas CURSOR FOR SELECT id, estancia FROM hotel.reservas ORDER BY lower(estancia);
BEGIN
    OPEN c_llegadas;
    -- La aplicación recibe este nombre y va pidiendo filas.
    RETURN c_llegadas::text;
END $$;

CREATE FUNCTION hotel.abrir_listado_salidas() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    c_salidas CURSOR FOR SELECT id, estancia FROM hotel.reservas ORDER BY upper(estancia);
BEGIN
    c_salidas := 'c_salidas';
    OPEN c_salidas;
    RETURN c_salidas::text;
END $$;

CREATE FUNCTION hotel.es_numero_habitacion(p text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM p::int;
    RETURN 'válido';
EXCEPTION WHEN invalid_text_representation THEN
    RETURN 'no válido';
END $$;

-- Servicios contratados como máscara de ocho posiciones.
CREATE FUNCTION hotel.to_bin(p integer) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT p::bit(8)::text $$;

CREATE FUNCTION hotel.mascara_servicios(p_habitacion int) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = hotel, public AS $$
DECLARE
    v text;
BEGIN
    SELECT to_bin(servicios) INTO v FROM habitaciones WHERE id = p_habitacion;
    RETURN v;
END $$;

-- Suma de control propia sobre texto.
CREATE FUNCTION hotel.crc32(p text) RETURNS bigint
LANGUAGE sql IMMUTABLE AS $$
    SELECT sum(ascii(substr(p, i, 1)) * i)::bigint FROM generate_series(1, length(p)) i
$$;

CREATE FUNCTION hotel.control_tarjeta(p_codigo text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = hotel, public AS $$
BEGIN
    RETURN crc32(p_codigo)::text;
END $$;

CREATE FUNCTION hotel.fichero_wal_de(p_lsn pg_lsn) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT substr(pg_walfile_name(p_lsn), 9) $$;

CREATE FUNCTION hotel.fichero_wal_copia() RETURNS text
LANGUAGE sql STABLE AS $$
    -- Inicio de la copia: justo en el límite de un segmento.
    SELECT hotel.fichero_wal_de('0/5000000')
$$;

CREATE FUNCTION hotel.fichero_wal_intermedio() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT hotel.fichero_wal_de('0/5000028') $$;

CREATE FUNCTION hotel.columnas_sin_ajuste(p_tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT count(*)::text FROM pg_attribute
     WHERE attrelid = p_tabla AND attnum > 0 AND NOT attisdropped
       AND attstattarget = -1
$$;

CREATE FUNCTION hotel.numero_restricciones(p_tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT count(*)::text FROM pg_constraint WHERE conrelid = p_tabla
$$;

CREATE FUNCTION hotel.numero_claves(p_tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT count(*)::text FROM pg_constraint WHERE conrelid = p_tabla AND contype IN ('p', 'f')
$$;

CREATE FUNCTION hotel.descuento_cliente(p_id int) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v int;
BEGIN
    SELECT (ficha -> 'descuento')::int INTO v FROM hotel.clientes WHERE id = p_id;
    RETURN 'descuento ' || coalesce(v, 0);
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'ficha por revisar';
END $$;

CREATE FUNCTION hotel.descuento_cliente_texto(p_id int) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT 'descuento ' || coalesce((ficha ->> 'descuento')::int, 0) FROM hotel.clientes WHERE id = p_id
$$;

CREATE FUNCTION hotel.compresion_opiniones() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v text;
BEGIN
    INSERT INTO hotel.opiniones
    SELECT 99, string_agg(md5(i::text), ' ') || repeat(' muy recomendable', 400) FROM generate_series(1, 60) i
    ON CONFLICT (id) DO UPDATE SET texto = excluded.texto || ' ';
    SELECT pg_column_compression(texto) INTO v FROM hotel.opiniones WHERE id = 99;
    DELETE FROM hotel.opiniones WHERE id = 99;
    RETURN v;
END $$;

CREATE FUNCTION hotel.resumen_mantenimiento() RETURNS text
LANGUAGE plpgsql STABLE AS $$
BEGIN
    -- Antes se leía pg_stat_bgwriter.buffers_backend y current_setting('lc_collate');
    /* También se probó con SET force_parallel_mode = on
       y con pg_stat_progress_vacuum.max_dead_tuples. Ya no hace falta. */
    RETURN (SELECT count(*)::text FROM hotel.habitaciones);
END $$;

CREATE FUNCTION hotel.avisos_instalacion() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_aviso text := 'No use SET standard_conforming_strings = off ni old_snapshot_threshold';
BEGIN
    RAISE DEBUG 'recuerde: promote_trigger_file y vacuum_defer_cleanup_age ya no existen';
    RETURN v_aviso;
END $$;

CREATE FUNCTION hotel.orden_configurado() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT (coalesce(current_setting('lc_collate', true),
                     (SELECT datcollate FROM pg_database WHERE datname = current_database())) <> '')::text
$$;

CREATE FUNCTION hotel.limite_cancelacion(p_entrada timestamp) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT to_char(p_entrada + interval '2 days 3 hours ago', 'YYYY-MM-DD HH24:MI')
$$;

CREATE FUNCTION hotel.preparar_carga() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE 'CREATE ' || 'UNLOGGED' || ' TABLE hotel.carga_tmp (id int, linea text)';
    EXECUTE 'INSERT INTO hotel.carga_tmp VALUES (1, ''a''), (2, ''b'')';
    EXECUTE 'DROP TABLE hotel.carga_tmp';
    RETURN 'carga lista';
END $$;

CREATE INDEX reservas_estado_idx ON hotel.reservas (estado) WHERE estado <> 'anulada';
CREATE INDEX clientes_control_idx ON hotel.clientes (hotel.crc32(nombre));
