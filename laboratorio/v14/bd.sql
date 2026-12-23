-- Base de datos de una operadora logística portuaria (PostgreSQL 14)
-- Carga: psql -v ON_ERROR_STOP=1 -U postgres -d laboratorio -f bd.sql
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE EXTENSION btree_gist;
CREATE EXTENSION adminpack;
CREATE EXTENSION citext;

CREATE SCHEMA almacen;
CREATE SCHEMA rutas;
CREATE SCHEMA control;

------------------------------------------------------------------ tablas
CREATE TABLE almacen.clientes (
  id      integer PRIMARY KEY,
  nombre  citext NOT NULL,
  tipo    "char" NOT NULL DEFAULT 'N',
  red     inet NOT NULL
);

CREATE TABLE almacen.envios (
  id          integer PRIMARY KEY,
  cliente_id  integer NOT NULL REFERENCES almacen.clientes (id),
  referencia  text NOT NULL UNIQUE,
  salida      timestamptz NOT NULL,
  llegada     timestamptz,
  peso        numeric(10,3) NOT NULL CHECK (peso > 0),
  atributos   jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE almacen.bultos (
  envio_id    integer NOT NULL REFERENCES almacen.envios (id) ON DELETE CASCADE,
  linea       integer NOT NULL,
  alto        numeric NOT NULL,
  ancho       numeric NOT NULL,
  superficie  numeric GENERATED ALWAYS AS (alto * ancho) STORED,
  PRIMARY KEY (envio_id, linea)
);

CREATE TABLE almacen.medidas (
  id         integer NOT NULL,
  largo      numeric NOT NULL,
  volumen    numeric
);
CREATE TABLE almacen.medidas_auto (
  id         integer NOT NULL,
  largo      numeric NOT NULL,
  volumen    numeric GENERATED ALWAYS AS (largo * 2) STORED
);
ALTER TABLE almacen.medidas_auto INHERIT almacen.medidas;

CREATE TABLE rutas.tramos (
  id       integer PRIMARY KEY,
  origen   text NOT NULL,
  destino  text NOT NULL,
  km       numeric NOT NULL,
  vigencia daterange NOT NULL,
  EXCLUDE USING gist (origen WITH =, destino WITH =, vigencia WITH &&)
);

CREATE TABLE public.tarifas (zona text PRIMARY KEY, precio numeric NOT NULL);

CREATE TABLE control.bases (
  datlastsysoid integer PRIMARY KEY,
  wal_write     bigint NOT NULL,
  parent        text
);

CREATE TABLE control.sucesos (id serial PRIMARY KEY, texto text NOT NULL);

INSERT INTO almacen.clientes VALUES
 (1,'Astilleros Nervión','N','10.1.0.0/16'),(2,'Frutas Levante','F','10.2.4.7'),(3,'Papelera Sur','V','192.168.5.0/24');
INSERT INTO almacen.envios VALUES
 (1,1,'ENV-001','2024-03-01 08:00+00','2024-03-02 09:30+00',120.5,'{"destino":"Bilbao","fragil":true}'),
 (2,2,'ENV-002','2024-03-03 10:00+00',NULL,40,'{"destino":"Róterdam"}'),
 (3,2,'ENV-003','2024-03-04 12:00+00','2024-03-04 20:00+00',7.25,'{}');
INSERT INTO almacen.bultos (envio_id,linea,alto,ancho) VALUES (1,1,2,3),(1,2,1,1.5),(2,1,4,2);
INSERT INTO almacen.medidas VALUES (1,5,11);
INSERT INTO almacen.medidas_auto (id,largo) VALUES (2,6);
INSERT INTO rutas.tramos VALUES
 (1,'Bilbao','Róterdam',1300,'[2024-01-01,2025-01-01)'),(2,'Valencia','Génova',900,'[2024-01-01,2025-01-01)');
INSERT INTO public.tarifas VALUES ('norte',10),('sur',12.5);
INSERT INTO control.bases VALUES (100,2048,'raiz'),(200,4096,'raiz');

------------------------------------------------------------------ índices
CREATE INDEX clientes_red_idx ON almacen.clientes USING gist (red);
CREATE INDEX clientes_red_nativa_idx ON almacen.clientes USING gist (red inet_ops);
CREATE INDEX envios_dia_idx ON almacen.envios (((salida AT TIME ZONE 'UTC')::date));
CREATE INDEX envios_atributos_idx ON almacen.envios USING gin (atributos jsonb_path_ops);

------------------------------------------------------------------ utilidades heredadas
CREATE FUNCTION public.json_exists(doc jsonb, clave text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$ SELECT doc ? clave $$;

CREATE FUNCTION public.regexp_count(cadena text, patron text) RETURNS integer
LANGUAGE sql IMMUTABLE AS $$
  SELECT count(*)::int FROM regexp_matches(cadena, patron, 'gi')
$$;

CREATE FUNCTION public.date_add(f timestamptz, i interval) RETURNS timestamptz
LANGUAGE plpgsql STABLE AS $$
BEGIN
  -- los domingos no se entrega: se pasa al lunes
  IF extract(isodow FROM (f + i) AT TIME ZONE 'UTC') = 7 THEN
    RETURN f + i + interval '1 day';
  END IF;
  RETURN f + i;
END $$;

CREATE FUNCTION public.precio_zona(z text) RETURNS numeric
LANGUAGE plpgsql STABLE AS $$
BEGIN
  RETURN (SELECT precio FROM tarifas WHERE zona = z);
END $$;

CREATE FUNCTION public.precio_zona_fijo(z text) RETURNS numeric
LANGUAGE plpgsql STABLE SET search_path = public AS $$
BEGIN
  RETURN (SELECT precio FROM tarifas WHERE zona = z);
END $$;

CREATE FUNCTION control.pg_is_in_backup() RETURNS boolean
LANGUAGE sql STABLE AS $$ SELECT false $$;

------------------------------------------------------------------ almacén
CREATE FUNCTION almacen.tiene_destino(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT JSON_EXISTS (atributos, 'destino')::text FROM almacen.envios WHERE id = p_id
$$;

CREATE FUNCTION almacen.es_fragil(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT "json_exists"(atributos, 'fragil')::text FROM almacen.envios WHERE id = p_id
$$;

CREATE FUNCTION almacen.cuenta_marcas(t text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT regexp_count(t, 'env')::text $$;

CREATE FUNCTION almacen.cuenta_marcas_v2(t text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT public.regexp_count(t, 'env')::text $$;

CREATE FUNCTION almacen.fecha_entrega(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT to_char(date_add(salida, interval '2 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD')
  FROM almacen.envios WHERE id = p_id
$$;

CREATE FUNCTION almacen.marca_etiqueta(t text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT encode(textsend(t::"char"::text), 'hex') $$;

CREATE FUNCTION almacen.envios_filtrados(p_min integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE format($q$SELECT count(*) FROM almacen.envios WHERE id > %sOR peso > 100$q$, p_min) INTO n;
  RETURN n::text;
END $$;

CREATE FUNCTION almacen.envios_filtrados_v2(p_min integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE format($q$SELECT count(*) FROM almacen.envios WHERE id > %s OR peso > 1e2$q$, p_min) INTO n;
  RETURN n::text;
END $$;

CREATE FUNCTION almacen.carga_ficticia() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  n bigint;
BEGIN
  CREATE TEMP TABLE IF NOT EXISTS carga_tmp (codigo integer) ON COMMIT DROP;
  COPY carga_tmp FROM PROGRAM 'echo 7; echo 8' WHERE codigo > 7 AND tableoid IS NOT NULL;
  SELECT count(*) INTO n FROM carga_tmp;
  RETURN n::text;
END $$;

CREATE FUNCTION almacen.carga_filtrada() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  n bigint;
BEGIN
  CREATE TEMP TABLE IF NOT EXISTS carga2_tmp (codigo integer) ON COMMIT DROP;
  COPY carga2_tmp FROM PROGRAM 'echo 7; echo 8' WHERE codigo > 7;
  SELECT count(*) INTO n FROM carga2_tmp WHERE tableoid IS NOT NULL;
  RETURN n::text;
END $$;

CREATE FUNCTION almacen.horas_transito(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT round(extract(epoch FROM llegada - salida) / 3600, 2)::text
  FROM almacen.envios WHERE id = p_id
$$;

CREATE FUNCTION almacen.superficie_total(p_id integer) RETURNS numeric
LANGUAGE sql STABLE
BEGIN ATOMIC
  SELECT sum(b.superficie) FROM almacen.bultos b WHERE b.envio_id = p_id;
END;

CREATE FUNCTION almacen.raices_neerlandes(t text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  idioma text := 'dutch';
BEGIN
  RETURN to_tsvector(idioma::regconfig, t)::text;
END $$;

CREATE FUNCTION almacen.cursor_envios() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  c_envios CURSOR FOR SELECT referencia FROM almacen.envios ORDER BY id;
BEGIN
  OPEN c_envios;
  RETURN CASE WHEN c_envios::text = 'c_envios' THEN 'portal c_envios' ELSE 'portal anónimo' END;
END $$;

CREATE FUNCTION almacen.recorre_envios() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  c_ref CURSOR FOR SELECT referencia FROM almacen.envios ORDER BY id;
  merge text := '';
BEGIN
  FOR r IN c_ref LOOP
    merge := merge || right(r.referencia, 1);
  END LOOP;
  RETURN merge;
END $$;

CREATE FUNCTION almacen.sorteo_muelle() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM setseed(0.42);
  RETURN 'muelle ' || (floor(random() * 1000000))::int;
END $$;

------------------------------------------------------------------ rutas
CREATE FUNCTION rutas.retraso(p_id integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  texto text := '3 hours' || ' AGO ' || '15 minutes';
BEGIN
  RETURN (SELECT ((salida AT TIME ZONE 'UTC') + texto::interval)::text
          FROM almacen.envios WHERE id = p_id);
END $$;

CREATE FUNCTION rutas.vista_temporal() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE 'CREATE TEMP TABLE tramos_largos (id int, km numeric) ON COMMIT DROP';
  EXECUTE 'CREATE   RULE "_RETURN"  AS ON
             SELECT TO tramos_largos DO INSTEAD
             SELECT id, km FROM rutas.tramos WHERE km > 1000';
  EXECUTE 'SELECT count(*) FROM tramos_largos' INTO n;
  EXECUTE 'DROP VIEW tramos_largos';
  RETURN n::text;
END $$;

CREATE TABLE rutas.tramos_cortos (id integer, km numeric);
CREATE RULE "_RETURN" AS ON SELECT TO rutas.tramos_cortos
  DO INSTEAD SELECT id, km FROM rutas.tramos WHERE km < 1000;

CREATE FUNCTION rutas.aviso_ruta(p_texto text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO control.sucesos (texto) VALUES ('SET old_snapshot_threshold; lc_ctype; ' || p_texto);
  RETURN 'GRANT RULE ON rutas.tramos: ' || p_texto;
END $$;

------------------------------------------------------------------ control
CREATE FUNCTION control.copia_nocturna() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  inicio pg_lsn;
BEGIN
  SELECT * INTO inicio FROM PG_Catalog . pg_START_backup
    ('nocturna', fast => true, exclusive => false);
  PERFORM pg_stop_backup(exclusive => false, wait_for_archive => false);
  RETURN CASE WHEN inicio IS NULL THEN 'fallo' ELSE 'hecha' END;
END $$;

CREATE FUNCTION control.estado_copia() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT CASE WHEN control.pg_is_in_backup() THEN 'sí' ELSE 'no' END $$;

CREATE FUNCTION control.ultimo_oid_sistema() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  col text := 'datlastsysoid';
  v   oid;
BEGIN
  EXECUTE format('SELECT %I FROM pg_database WHERE datname = current_database()', col) INTO v;
  RETURN CASE WHEN v > 0 THEN 'ok' ELSE 'raro' END;
END $$;

CREATE FUNCTION control.ultimo_oid_propio() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT max(datlastsysoid)::text || max(parent) FROM control.bases $$;

CREATE FUNCTION control.idioma_caracteres() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  v text;
BEGIN
  EXECUTE 'SHOW ' || 'lc_' || 'ctype' INTO v;
  RETURN CASE WHEN v IS NULL THEN 'vacío' ELSE 'definido' END;
END $$;

CREATE FUNCTION control.idioma_mensajes() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  v text;
BEGIN
  EXECUTE 'SHOW ' || 'lc_' || 'monetary' INTO v;
  RETURN CASE WHEN v IS NULL THEN 'vacío' ELSE 'definido' END;
END $$;

CREATE FUNCTION control.umbral_instantaneas() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT current_setting('old_snapshot_threshold') $$;

CREATE FUNCTION control.umbral_opcional() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT coalesce(nullif(current_setting('old_snapshot_threshold', true), '-1'), 'desactivado')
$$;

CREATE FUNCTION control.buffers_procesos() RETURNS text
LANGUAGE sql STABLE
BEGIN ATOMIC
  SELECT CASE WHEN buffers_backend >= 0 THEN 'ok' ELSE 'raro' END FROM pg_stat_bgwriter;
END;

CREATE FUNCTION control.nombres_slru() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count(*)::text FROM pg_stat_slru WHERE name IN ('Notify', 'Xact', 'Subtrans')
$$;

CREATE FUNCTION control.permisos_propietario() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count(*)::text
  FROM aclexplode(acldefault('r', (SELECT relowner FROM pg_class WHERE oid = 'almacen.envios'::regclass)))
$$;

CREATE FUNCTION control.concede_reglas() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  permisos text[] := ARRAY['select', 'rule'];
  p text;
BEGIN
  FOREACH p IN ARRAY permisos LOOP
    EXECUTE format('GRANT %s ON %I.%I TO CURRENT_USER', p, 'rutas', 'tramos');
  END LOOP;
  RETURN array_to_string(permisos, '+');
END $$;

CREATE FUNCTION control.zonas_utc() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count(*)::text FROM pg_timezone_abbrevs () AS z WHERE z.abbrev = 'UTC'
$$;

CREATE FUNCTION control.contexto_padre() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT m.parent::text FROM pg_backend_memory_contexts m
  WHERE m.name = 'CacheMemoryContext' LIMIT 1
$$;

CREATE FUNCTION control.contexto_nivel() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT m.level::text FROM pg_catalog.pg_backend_memory_contexts m
  WHERE m.name = 'TopMemoryContext'
$$;

CREATE FUNCTION control.plan_envios() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  l text;
  hay boolean := false;
BEGIN
  FOR l IN EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF) SELECT * FROM almacen.envios' LOOP
    hay := hay OR l ~ 'Buffers:';
  END LOOP;
  RETURN CASE WHEN hay THEN 'con buffers' ELSE 'sin buffers' END;
END $$;

CREATE FUNCTION control.compilacion_jit() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT 'jit=' || current_setting('jit') $$;

CREATE FUNCTION control.escapa_antiguo() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  r text;
BEGIN
  PERFORM set_config('standard_conforming_' || 'strings', 'off', true);
  EXECUTE 'SELECT ''a\\b''' INTO r;
  RETURN r;
END $$;

CREATE FUNCTION control.regenera_tarifario() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  REFRESH MATERIALIZED VIEW control.tarifario;
  RETURN (SELECT sum(precio)::text FROM control.tarifario);
END $$;

CREATE FUNCTION control.regenera_tarifario_fijo() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  REFRESH MATERIALIZED VIEW control.tarifario_fijo;
  RETURN (SELECT sum(precio)::text FROM control.tarifario_fijo);
END $$;

CREATE FUNCTION control.anota_envio() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO control.sucesos (texto) VALUES (TG_OP || ' ' || NEW.referencia);
  RETURN NULL;
END $$;

CREATE TRIGGER envios_anota AFTER INSERT OR UPDATE ON almacen.envios
FOR EACH ROW EXECUTE FUNCTION control.anota_envio();

CREATE PROCEDURE almacen.cierra_envio(IN p_id integer, OUT estado text)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE almacen.envios SET llegada = coalesce(llegada, salida + interval '3 days') WHERE id = p_id;
  estado := CASE WHEN FOUND THEN 'cerrado' ELSE 'no existe' END;
END $$;

------------------------------------------------------------------ vistas
CREATE VIEW control.escritura_wal AS
  SELECT w.wal_records, w.wal_write AS escrituras FROM pg_stat_wal w;

CREATE VIEW control.volumen_wal AS
  SELECT (w.wal_records >= 0)::text AS valido FROM pg_stat_wal w;

CREATE VIEW almacen.envios_abiertos AS
  SELECT referencia, extract(day FROM salida AT TIME ZONE 'UTC') AS dia
  FROM almacen.envios WHERE llegada IS NULL;

CREATE MATERIALIZED VIEW control.tarifario AS
  SELECT zona, public.precio_zona(zona) AS precio FROM public.tarifas
  WITH NO DATA;

CREATE MATERIALIZED VIEW control.tarifario_fijo AS
  SELECT zona, public.precio_zona_fijo(zona) AS precio FROM public.tarifas;
