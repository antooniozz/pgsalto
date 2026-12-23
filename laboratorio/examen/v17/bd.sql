-- Club Deportivo Ribera - socios, cuotas, instalaciones, competición
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE EXTENSION IF NOT EXISTS citext;
CREATE EXTENSION IF NOT EXISTS unaccent;
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS ltree;

CREATE SCHEMA club;
CREATE SCHEMA liga;
CREATE SCHEMA ops;

CREATE TEXT SEARCH CONFIGURATION club.busqueda (COPY = pg_catalog.spanish);
ALTER TEXT SEARCH CONFIGURATION club.busqueda ALTER MAPPING FOR hword, hword_part, word WITH public.unaccent, pg_catalog.spanish_stem;

-- identificadores ordenables por tiempo
CREATE FUNCTION public.uuidv7() RETURNS uuid LANGUAGE sql VOLATILE AS $$
    SELECT encode(set_bit(set_bit(overlay(uuid_send(gen_random_uuid())
             PLACING substring(int8send(floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint) FROM 3) FROM 1 FOR 6), 52, 1), 53, 1), 'hex')::uuid
$$;

CREATE TABLE club.categoria (
    id smallint PRIMARY KEY,
    nombre text NOT NULL UNIQUE,
    ruta ltree NOT NULL,
    edad int4range NOT NULL,
    cuota numeric(7,2) NOT NULL
);

CREATE TABLE club.socio (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    codigo uuid NOT NULL DEFAULT uuidv7(),
    nombre text NOT NULL,
    apellidos text NOT NULL,
    correo citext UNIQUE,
    nacimiento date NOT NULL,
    categoria_id smallint NOT NULL REFERENCES club.categoria (id) ON DELETE RESTRICT,
    alta date NOT NULL DEFAULT current_date,
    baja date,
    domicilio text,
    preferencias jsonb NOT NULL DEFAULT '{}',
    nombre_completo text GENERATED ALWAYS AS (apellidos || ', ' || nombre) STORED,
    CONSTRAINT socio_fechas_check CHECK (baja IS NULL OR baja >= alta)
);

CREATE TABLE club.cuota (
    socio_id integer NOT NULL REFERENCES club.socio (id) ON DELETE RESTRICT,
    periodo date NOT NULL,
    importe numeric(7,2) NOT NULL,
    pagada boolean NOT NULL DEFAULT false,
    PRIMARY KEY (socio_id, periodo)
);

CREATE TABLE club.instalacion (
    id serial PRIMARY KEY,
    nombre text NOT NULL,
    descripcion text,
    tarifa_hora numeric(6,2) NOT NULL DEFAULT 0,
    etiquetas text[] NOT NULL DEFAULT '{}',
    normas text,
    ts tsvector GENERATED ALWAYS AS (to_tsvector('club.busqueda'::regconfig, nombre || ' ' || coalesce(descripcion, ''))) STORED
);

CREATE TABLE club.reserva (
    id serial PRIMARY KEY,
    instalacion_id integer NOT NULL REFERENCES club.instalacion (id),
    socio_id integer NOT NULL REFERENCES club.socio (id),
    franja tstzrange NOT NULL,
    EXCLUDE USING gist (instalacion_id WITH =, franja WITH &&)
);

CREATE TABLE liga.equipo (
    id serial PRIMARY KEY,
    nombre text NOT NULL UNIQUE,
    categoria_id smallint REFERENCES club.categoria (id)
);

CREATE TABLE liga.partido (
    id serial PRIMARY KEY,
    jornada integer NOT NULL,
    local_id integer NOT NULL REFERENCES liga.equipo (id),
    visitante_id integer NOT NULL REFERENCES liga.equipo (id),
    goles_local integer,
    goles_visitante integer,
    acta jsonb,
    CHECK (local_id <> visitante_id)
);

CREATE TABLE liga.clasificacion (
    equipo_id integer PRIMARY KEY REFERENCES liga.equipo (id) ON DELETE CASCADE,
    puntos integer NOT NULL DEFAULT 0,
    goles integer NOT NULL DEFAULT 0
);

CREATE UNLOGGED TABLE ops.sesion_web (token text PRIMARY KEY, socio_id integer, caduca timestamptz);
CREATE TABLE ops.hist_tablas AS SELECT now() AS momento, * FROM pg_stat_user_tables WITH NO DATA;
CREATE TABLE ops.hist_indices AS SELECT now() AS momento, * FROM pg_stat_user_indexes WITH NO DATA;
CREATE TABLE ops.hist_resumen (momento timestamptz NOT NULL DEFAULT now(), tabla name, lecturas bigint, inserciones bigint);

INSERT INTO club.categoria VALUES
    (1, 'Alevín', 'club.base.alevin', '[6,12)', 18.00), (2, 'Juvenil', 'club.base.juvenil', '[12,18)', 24.50),
    (3, 'Adulto', 'club.senior.adulto', '[18,65)', 39.90), (4, 'Veterano', 'club.senior.veterano', '[65,120)', 20.00);

INSERT INTO club.socio (nombre, apellidos, correo, nacimiento, categoria_id, alta, domicilio, preferencias) VALUES
    ('Aitor', 'Lasa Peña', 'Aitor.Lasa@club.example', '1988-04-12', 3, '2019-01-10', 'Calle Mayor 5, 2º izquierda', '{"boletin":true,"talla":"L","dorsal":7}'),
    ('Nerea', 'Ortiz Gil', 'nerea@club.example', '2010-09-01', 2, '2021-09-15', 'Paseo del Río 18', '{"boletin":false,"dorsal":null}'),
    ('Tomás', 'Ibáñez Roca', 'tomas.i@club.example', '1950-12-24', 4, '2001-05-02', 'Avenida Europa 3, 4ª planta', '{"talla":"M"}'),
    ('Olivia', 'Cano Vega', NULL, '2015-03-30', 1, '2023-02-01', NULL, '{}'),
    ('Rubén', 'Sáez Mora', 'RUBEN@club.example', '1995-07-07', 3, '2020-11-11', 'Plaza Nueva 1', '{"boletin":true,"dorsal":10}');

INSERT INTO club.cuota
    SELECT s.id, (date '2024-01-01' + m * interval '1 month')::date, c.cuota, (s.id + m) % 4 <> 0
      FROM club.socio s JOIN club.categoria c ON c.id = s.categoria_id CROSS JOIN generate_series(0, 5) m;

INSERT INTO club.instalacion (nombre, descripcion, tarifa_hora, etiquetas, normas) VALUES
    ('Pista de pádel 1', 'Césped artificial e iluminación nocturna', 12.00, '{padel,exterior,luz,padel}',
     (SELECT string_agg('Artículo ' || i || ': el socio cuidará el material y dejará la pista libre a la hora indicada. ', '' ORDER BY i) FROM generate_series(1, 300) i)),
    ('Piscina cubierta', 'Vaso de 25 metros, sesiones de natación y rehabilitación', 6.50, '{agua,interior}', 'Gorro obligatorio'),
    ('Sala de musculación', 'Máquinas y peso libre', 4.00, '{interior,gimnasio}', NULL),
    ('Frontón', NULL, 5.00, '{exterior}', NULL);

INSERT INTO club.reserva (instalacion_id, socio_id, franja) VALUES
    (1, 1, '[2024-05-03 18:00+00,2024-05-03 19:30+00)'), (1, 5, '[2024-05-03 19:30+00,2024-05-03 21:00+00)'), (2, 3, '[2024-05-04 09:00+00,2024-05-04 10:00+00)');

INSERT INTO liga.equipo (nombre, categoria_id) VALUES ('Ribera A', 3), ('Ribera B', 3), ('Atlético Vega', 3), ('San Roque', 3);
INSERT INTO liga.partido (jornada, local_id, visitante_id, goles_local, goles_visitante, acta) VALUES
    (1, 1, 2, 3, 1, '{"arbitro":"P. Lamas","goles":[{"dorsal":7,"minuto":12},{"dorsal":10,"minuto":40},{"dorsal":7,"minuto":77}]}'),
    (1, 3, 4, 0, 0, '{"arbitro":"R. Souto","goles":[]}'),
    (2, 1, 3, 2, 2, '{"arbitro":"P. Lamas","goles":[{"dorsal":10,"minuto":5}]}'),
    (2, 4, 2, 0, 1, NULL),
    (3, 2, 3, NULL, NULL, NULL);

-- ---------------------------------------------------------------- comunes
CREATE FUNCTION public.array_sort(anyarray) RETURNS anyarray LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY(SELECT DISTINCT x FROM unnest($1) AS x WHERE x IS NOT NULL ORDER BY 1)
$$;

CREATE FUNCTION public.array_reverse(anyarray) RETURNS anyarray LANGUAGE sql IMMUTABLE AS $$
    SELECT ARRAY(SELECT $1[i] FROM generate_subscripts($1, 1) AS i ORDER BY i DESC)
$$;

CREATE FUNCTION public.mascara(p_correo citext) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT left(split_part($1::text, '@', 1), 2) || '***@' || split_part($1::text, '@', 2)
$$;

-- ---------------------------------------------------------------- socios
CREATE FUNCTION club.edad(p_socio integer, p_fecha date) RETURNS integer LANGUAGE sql STABLE
BEGIN ATOMIC
    SELECT date_part('year', age(p_fecha, nacimiento))::integer FROM club.socio WHERE id = p_socio;
END;

CREATE FUNCTION club.categoria_por_edad(p_edad integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT nombre FROM club.categoria WHERE edad @> $1
$$;

CREATE FUNCTION club.eliminar_socio(p_id integer) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM club.socio WHERE id = p_id;
    RETURN CASE WHEN FOUND THEN 'eliminado' ELSE 'no encontrado' END;
EXCEPTION WHEN foreign_key_violation THEN
    RETURN 'tiene cuotas o reservas: usar baja lógica';
END;
$$;

CREATE FUNCTION club.eliminar_categoria(p_id smallint) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM club.categoria WHERE id = p_id;
    RETURN 'eliminada';
EXCEPTION WHEN restrict_violation OR foreign_key_violation THEN
    RETURN 'categoría en uso';
END;
$$;

CREATE FUNCTION club.api_borrar(p_recurso text, p_id integer) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_estado text;
    v_http integer;
BEGIN
    EXECUTE format('DELETE FROM club.%I WHERE id = $1', p_recurso) USING p_id;
    RETURN jsonb_build_object('status', 204);
EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_estado = RETURNED_SQLSTATE;
    CASE v_estado
        WHEN '23503' THEN v_http := 409;
        WHEN '42P01' THEN v_http := 404;
        WHEN '22P02' THEN v_http := 400;
    END CASE;
    RETURN jsonb_build_object('status', v_http);
END;
$$;

CREATE FUNCTION club.api_reservar(p_instalacion integer, p_socio integer, p_franja tstzrange) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_estado text;
BEGIN
    INSERT INTO club.reserva (instalacion_id, socio_id, franja) VALUES (p_instalacion, p_socio, p_franja);
    RETURN jsonb_build_object('status', 201);
EXCEPTION WHEN integrity_constraint_violation OR exclusion_violation THEN
    GET STACKED DIAGNOSTICS v_estado = RETURNED_SQLSTATE;
    RETURN jsonb_build_object('status', CASE v_estado WHEN '23503' THEN 422 WHEN '23P01' THEN 409 ELSE 500 END);
END;
$$;

CREATE FUNCTION club.dorsal(p_socio integer) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    v integer;
BEGIN
    SELECT (preferencias -> 'dorsal')::integer INTO v FROM club.socio WHERE id = p_socio;
    RETURN coalesce('dorsal ' || v, 'sin asignar');
EXCEPTION WHEN invalid_parameter_value THEN
    RETURN 'revisar ficha';
END;
$$;

CREATE FUNCTION club.talla(p_socio integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT coalesce(json_value(preferencias, '$.talla'), 'única') FROM club.socio WHERE id = $1
$$;

CREATE FUNCTION club.etiqueta_envio(p_socio integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT upper(public.unaccent(nombre || ' ' || apellidos)) || E'\n' || upper(public.unaccent(domicilio)) FROM club.socio WHERE id = $1
$$;

CREATE FUNCTION club.usuario_web(p_socio integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT lower(left(public.unaccent(nombre), 1) || split_part(public.unaccent(apellidos), ' ', 1)) || id FROM club.socio WHERE id = $1
$$;

CREATE FUNCTION club.buscar_socio(p_correo text) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT nombre_completo || ' <' || public.mascara(correo) || '>' FROM club.socio WHERE correo = $1::citext
$$;

CREATE FUNCTION club.version_codigo(p_socio integer) RETURNS integer LANGUAGE sql STABLE AS $$
    SELECT uuid_extract_version(codigo)::integer FROM club.socio WHERE id = $1
$$;

CREATE FUNCTION club.tg_socio_normaliza() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.nombre := btrim(regexp_replace(NEW.nombre, '\s+', ' ', 'g'));
    NEW.apellidos := btrim(NEW.apellidos);
    RETURN NEW;
END;
$$;
CREATE TRIGGER socio_normaliza BEFORE INSERT OR UPDATE OF nombre, apellidos ON club.socio FOR EACH ROW EXECUTE FUNCTION club.tg_socio_normaliza();

-- ---------------------------------------------------------------- cuotas e instalaciones
CREATE FUNCTION club.deuda(p_socio integer) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT coalesce(sum(importe) FILTER (WHERE NOT pagada), 0) FROM club.cuota WHERE socio_id = $1
$$;

CREATE FUNCTION club.periodos_impagados(p_socio integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT json_array(SELECT to_char(periodo, 'YYYY-MM') FROM club.cuota WHERE socio_id = $1 AND NOT pagada ORDER BY periodo)::text
$$;

CREATE FUNCTION club.resumen_cuotas(p_socio integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT json_array(count(*), sum(importe), min(periodo))::text FROM club.cuota WHERE socio_id = $1
$$;

CREATE PROCEDURE club.generar_cuotas(p_periodo date) LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO club.cuota (socio_id, periodo, importe)
    SELECT s.id, date_trunc('month', p_periodo)::date, c.cuota FROM club.socio s JOIN club.categoria c ON c.id = s.categoria_id WHERE s.baja IS NULL
    ON CONFLICT (socio_id, periodo) DO NOTHING;
END;
$$;

CREATE FUNCTION club.etiquetas(p_instalacion integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT array_to_string(array_sort(etiquetas), ',') FROM club.instalacion WHERE id = $1
$$;

CREATE FUNCTION club.etiquetas_inversas(p_instalacion integer) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT array_to_string(array_reverse(etiquetas), ',') FROM club.instalacion WHERE id = $1
$$;

CREATE FUNCTION club.buscar_instalacion(p_texto text) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT coalesce(string_agg(nombre, '; ' ORDER BY nombre), 'sin resultados') FROM club.instalacion WHERE ts @@ websearch_to_tsquery('club.busqueda', $1)
$$;

CREATE FUNCTION club.peso_normas(p_instalacion integer) RETURNS integer LANGUAGE sql STABLE AS $$
    SELECT pg_column_size(normas) FROM club.instalacion WHERE id = $1
$$;

CREATE FUNCTION club.longitud_normas(p_instalacion integer) RETURNS integer LANGUAGE sql STABLE AS $$
    SELECT octet_length(normas) FROM club.instalacion WHERE id = $1
$$;

CREATE FUNCTION club.importe_reserva(p_reserva integer) RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT round(i.tarifa_hora * extract(epoch FROM upper(r.franja) - lower(r.franja)) / 3600, 2)
      FROM club.reserva r JOIN club.instalacion i ON i.id = r.instalacion_id WHERE r.id = $1
$$;

CREATE FUNCTION club.importar_normas(p_texto text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v text;
BEGIN
    SET LOCAL standard_conforming_strings = off;
    EXECUTE 'SELECT ' || quote_literal(p_texto) INTO v;
    RETURN initcap(v);
END;
$$;

CREATE FUNCTION club.importar_socio_csv(p_linea text) RETURNS text LANGUAGE plpgsql
    SET escape_string_warning TO 'off' AS $$
DECLARE
    v text[] := string_to_array(p_linea, ',');
BEGIN
    RETURN format('%s %s (%s)', btrim(v[2]), btrim(v[1]), to_date(btrim(v[3]), 'DD/MM/YYYY'));
END;
$$;

CREATE FUNCTION club.normalizar_iban(p_iban text) RETURNS text LANGUAGE plpgsql
    SET standard_conforming_strings TO 'on' SET search_path TO club, public AS $$
BEGIN
    RETURN regexp_replace(upper(p_iban), '[^A-Z0-9]', '', 'g');
END;
$$;

CREATE FUNCTION club.frase_carnet(p_texto text) RETURNS text LANGUAGE sql
    SET standard_conforming_strings TO 'off' AS 'SELECT upper(btrim($1))';

-- ---------------------------------------------------------------- liga
CREATE FUNCTION liga.recalcular() RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_ins integer := 0;
    v_total integer := 0;
    r record;
BEGIN
    DELETE FROM liga.clasificacion WHERE equipo_id = 1;
    FOR r IN
        MERGE INTO liga.clasificacion c
        USING (
            SELECT e.id,
                   coalesce(sum(CASE WHEN x.gf > x.gc THEN 3 WHEN x.gf = x.gc THEN 1 ELSE 0 END), 0) AS puntos,
                   coalesce(sum(x.gf), 0) AS goles
              FROM liga.equipo e
              LEFT JOIN (SELECT local_id AS eq, goles_local AS gf, goles_visitante AS gc FROM liga.partido WHERE goles_local IS NOT NULL
                         UNION ALL SELECT visitante_id, goles_visitante, goles_local FROM liga.partido WHERE goles_local IS NOT NULL) x ON x.eq = e.id
             GROUP BY e.id) n ON n.id = c.equipo_id
        WHEN MATCHED THEN UPDATE SET puntos = n.puntos, goles = n.goles
        WHEN NOT MATCHED THEN INSERT VALUES (n.id, n.puntos, n.goles)
        RETURNING merge_action() AS accion
    LOOP
        v_total := v_total + 1;
        IF r.accion = 'INSERT' THEN v_ins := v_ins + 1; END IF;
    END LOOP;
    RETURN v_total || ' equipos';
END;
$$;

CREATE FUNCTION liga.goleadores() RETURNS text LANGUAGE sql STABLE AS $$
    SELECT string_agg(dorsal || ':' || n, ' ' ORDER BY n DESC, dorsal)
      FROM (SELECT g.dorsal, count(*) AS n FROM liga.partido p, JSON_TABLE(p.acta, '$.goles[*]' COLUMNS (dorsal int PATH '$.dorsal', minuto int PATH '$.minuto')) AS g GROUP BY g.dorsal) t
$$;

CREATE FUNCTION liga.calendario(p_equipo integer) RETURNS SETOF text LANGUAGE plpgsql STABLE AS $$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT p.jornada, a.nombre AS casa, b.nombre AS fuera FROM liga.partido p JOIN liga.equipo a ON a.id = p.local_id JOIN liga.equipo b ON b.id = p.visitante_id
              WHERE p_equipo IN (p.local_id, p.visitante_id) ORDER BY p.jornada LOOP
        RETURN NEXT format('J%s %s - %s', r.jornada, r.casa, r.fuera);
    END LOOP;
END;
$$;

CREATE VIEW liga.v_tabla AS
    SELECT e.nombre, count(p.id) AS jugados, sum(CASE WHEN p.local_id = e.id THEN p.goles_local ELSE p.goles_visitante END) AS a_favor
      FROM liga.equipo e LEFT JOIN liga.partido p ON e.id IN (p.local_id, p.visitante_id) AND p.goles_local IS NOT NULL GROUP BY e.nombre;

CREATE VIEW club.v_ocupacion AS
    SELECT i.nombre, count(r.id) AS reservas, coalesce(sum(upper(r.franja) - lower(r.franja)), interval '0') AS tiempo
      FROM club.instalacion i LEFT JOIN club.reserva r ON r.instalacion_id = i.id GROUP BY i.nombre;

CREATE INDEX socio_apellidos_idx ON club.socio (lower(apellidos), lower(nombre));
CREATE INDEX instalacion_ts_idx ON club.instalacion USING gin (ts);
CREATE INDEX categoria_ruta_idx ON club.categoria USING gist (ruta);
CREATE INDEX cuota_impagada_idx ON club.cuota (periodo) INCLUDE (importe) WHERE NOT pagada;

-- ---------------------------------------------------------------- operación
CREATE FUNCTION ops.guardar_uso_tablas() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO ops.hist_tablas SELECT now(), t.* FROM pg_stat_user_tables AS t WHERE t.schemaname = 'club';
    RETURN 'tablas ok';
END;
$$;

CREATE FUNCTION ops.guardar_uso_indices() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO ops.hist_indices SELECT now(), i.* FROM pg_stat_user_indexes AS i WHERE i.schemaname = 'club';
    RETURN 'indices ok';
END;
$$;

CREATE FUNCTION ops.guardar_resumen() RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO ops.hist_resumen (tabla, lecturas, inserciones) SELECT relname, seq_scan + coalesce(idx_scan, 0), n_tup_ins FROM pg_stat_user_tables WHERE schemaname = 'liga';
    RETURN 'resumen ok';
END;
$$;

CREATE FUNCTION ops.documentar_restricciones(p_tabla regclass) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
    r record;
    v text := '';
BEGIN
    FOR r IN SELECT contype, count(*) AS n FROM pg_constraint WHERE conrelid = p_tabla GROUP BY contype ORDER BY contype LOOP
        CASE r.contype
            WHEN 'c' THEN v := v || r.n || ' validaciones, ';
            WHEN 'f' THEN v := v || r.n || ' ajenas, ';
            WHEN 'p' THEN v := v || r.n || ' primaria, ';
            WHEN 'u' THEN v := v || r.n || ' únicas, ';
            WHEN 'x' THEN v := v || r.n || ' exclusión, ';
        END CASE;
    END LOOP;
    RETURN rtrim(v, ', ');
END;
$$;

CREATE FUNCTION ops.total_restricciones(p_esquema text) RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT count(*) FROM pg_constraint WHERE connamespace = $1::regnamespace
$$;

CREATE FUNCTION ops.total_claves(p_esquema text) RETURNS bigint LANGUAGE sql STABLE AS $$
    SELECT count(*) FROM pg_constraint WHERE connamespace = $1::regnamespace AND contype IN ('p', 'u', 'f')
$$;

CREATE FUNCTION ops.volcar_reservas(p_anio integer) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    n integer;
BEGIN
    DROP TABLE IF EXISTS ops.reservas_tmp;
    CREATE UNLOGGED TABLE ops.reservas_tmp (dia date NOT NULL, socio_id integer) PARTITION BY LIST (dia);
    CREATE UNLOGGED TABLE ops.reservas_tmp_resto PARTITION OF ops.reservas_tmp DEFAULT;
    INSERT INTO ops.reservas_tmp SELECT (lower(franja) AT TIME ZONE 'UTC')::date, socio_id FROM club.reserva WHERE date_part('year', lower(franja)) = p_anio;
    SELECT count(DISTINCT dia) INTO n FROM ops.reservas_tmp;
    DROP TABLE ops.reservas_tmp;
    RETURN n;
END;
$$;

CREATE FUNCTION ops.abrir_sesion(p_token text, p_socio integer) RETURNS text LANGUAGE sql AS $$
    INSERT INTO ops.sesion_web VALUES ($1, $2, now() + interval '30 min')
    ON CONFLICT (token) DO UPDATE SET caduca = excluded.caduca RETURNING token || '/' || socio_id
$$;

CREATE FUNCTION ops.probar_carga() RETURNS integer LANGUAGE plpgsql AS $$
DECLARE
    v_con name;
    n integer := 0;
BEGIN
    CREATE TEMP TABLE copia_carga (LIKE club.cuota INCLUDING ALL) ON COMMIT DROP;
    FOR v_con IN SELECT conname FROM pg_constraint WHERE conrelid = 'copia_carga'::regclass ORDER BY contype LOOP
        EXECUTE 'ALTER TABLE copia_carga DROP CONSTRAINT ' || quote_ident(v_con);
        n := n + 1;
    END LOOP;
    DROP TABLE copia_carga;
    RETURN n;
END;
$$;

CREATE VIEW ops.v_wal AS
    SELECT wal_records, wal_bytes, wal_buffers_full, wal_write, wal_sync, stats_reset FROM pg_stat_wal;

CREATE VIEW ops.v_es_disco AS
    SELECT backend_type, object, context, reads * op_bytes AS bytes_leidos, writes * op_bytes AS bytes_escritos FROM pg_stat_io WHERE reads > 0 OR writes > 0;

CREATE VIEW ops.v_checkpoint AS
    SELECT num_timed, num_requested, buffers_written FROM pg_stat_checkpointer;
