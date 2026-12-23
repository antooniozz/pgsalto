-- Base de datos de una clínica (PostgreSQL 13)
-- Carga: psql -v ON_ERROR_STOP=1 -U postgres -d laboratorio -f bd.sql
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE EXTENSION hstore;
CREATE EXTENSION pg_trgm;

CREATE SCHEMA clinica;
CREATE SCHEMA informes;
CREATE SCHEMA mantenimiento;

------------------------------------------------------------------ tablas
CREATE TABLE clinica.pacientes (
  id           integer PRIMARY KEY,
  nombre       text NOT NULL,
  apellidos    text NOT NULL,
  nacimiento   date NOT NULL,
  telefono     text,
  alergias     text[] NOT NULL DEFAULT '{}',
  extras       hstore,
  ficha        jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE clinica.medicos (
  id           integer PRIMARY KEY,
  nombre       text NOT NULL,
  especialidad text NOT NULL
);

CREATE TABLE clinica.citas (
  id           integer PRIMARY KEY,
  paciente_id  integer NOT NULL CONSTRAINT citas_paciente_fk
               REFERENCES clinica.pacientes (id) ON DELETE RESTRICT,
  medico_id    integer NOT NULL CONSTRAINT citas_medico_fk
               REFERENCES clinica.medicos (id),
  inicio       timestamp NOT NULL,
  duracion     interval NOT NULL DEFAULT '20 minutes',
  estado       text NOT NULL DEFAULT 'pendiente',
  notas        text
);

CREATE TABLE clinica.zonas_ambulancia (
  id       integer PRIMARY KEY,
  nombre   text NOT NULL,
  cobertura circle NOT NULL,
  base     point NOT NULL
);

CREATE TABLE clinica.accesos (
  id          integer PRIMARY KEY,
  "system_user" text,
  accion      text NOT NULL,
  oid         integer
);

CREATE TABLE clinica.auditoria (
  id      serial PRIMARY KEY,
  tabla   text NOT NULL,
  accion  text NOT NULL,
  detalle jsonb
);

CREATE TABLE clinica.facturas (
  id      integer PRIMARY KEY,
  cita_id integer NOT NULL REFERENCES clinica.citas (id),
  base    numeric(10,2) NOT NULL,
  iva     numeric(10,2) GENERATED ALWAYS AS (round(base * 0.10, 2)) STORED
);

-- Histórico propio de métricas: se rellena desde un cron externo
CREATE TABLE mantenimiento.pg_stat_bgwriter (
  tomada            date PRIMARY KEY,
  checkpoints_timed bigint NOT NULL,
  buffers_backend   bigint NOT NULL
);

INSERT INTO clinica.pacientes VALUES
 (1,'Ana','Ruiz Soto','1980-04-12','600-111-222','{penicilina}','seguro=>"Sanitas", grupo=>"A+"','{"nombre":"Ana","peso":61}'),
 (2,'Luis','Mora Gil','1975-11-30','600.333.444','{polen,látex}','seguro=>"Adeslas"','{"nombre":"Luis","peso":82}'),
 (3,'Eva','Sanz Pi','2001-01-05',NULL,'{}',NULL,'{"nombre":"Eva"}');
INSERT INTO clinica.medicos VALUES (1,'Dra. Vidal','cardiología'),(2,'Dr. Pons','pediatría');
INSERT INTO clinica.citas VALUES
 (1,1,1,'2024-01-05 10:00','30 minutes','atendida','revisión anual'),
 (2,2,1,'2024-01-05 11:15','20 minutes','atendida',E'dolor\nleve'),
 (3,1,2,'2024-02-10 09:30','45 minutes','pendiente',NULL);
INSERT INTO clinica.zonas_ambulancia VALUES
 (1,'Centro','<(0,0),5>','(0,0)'),(2,'Norte','<(0,20),6>','(1,19)');
INSERT INTO clinica.accesos VALUES (1,'recepcion01','login',501),(2,'recepcion02','logout',502);
INSERT INTO clinica.facturas (id,cita_id,base) VALUES (1,1,80),(2,2,55.50);
INSERT INTO mantenimiento.pg_stat_bgwriter VALUES ('2024-01-01',120,40),('2024-01-02',144,51);

------------------------------------------------------------------ operadores y agregados
CREATE FUNCTION clinica.a_porcentaje(numeric) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT round($1 * 100, 1)::text || ' %' $$;

CREATE OPERATOR clinica.%% (LEFTARG = numeric, PROCEDURE = clinica.a_porcentaje);

CREATE FUNCTION clinica.normaliza_codigo(text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT upper(btrim($1)) $$;

CREATE OPERATOR clinica.@# (RIGHTARG = text, PROCEDURE = clinica.normaliza_codigo);

CREATE AGGREGATE clinica.juntar_valores (anyelement) (
  SFUNC = array_append, STYPE = anyarray, INITCOND = '{}'
);

CREATE FUNCTION clinica.acumula_texto(text[], text) RETURNS text[]
LANGUAGE sql IMMUTABLE AS $$ SELECT array_append($1, upper($2)) $$;

CREATE AGGREGATE clinica.juntar_textos (text) (
  SFUNC = clinica.acumula_texto, STYPE = text[], INITCOND = '{}'
);

------------------------------------------------------------------ índices
CREATE INDEX citas_inicio_idx ON clinica.citas (inicio);
CREATE INDEX citas_duracion_txt_idx ON clinica.citas ((duracion::text));
CREATE INDEX citas_minutos_idx ON clinica.citas ((date_part('minute', duracion)));
CREATE INDEX pacientes_nombre_trgm_idx ON clinica.pacientes USING gin (nombre gin_trgm_ops);

------------------------------------------------------------------ cálculos clínicos
CREATE FUNCTION clinica.combinaciones_farmacos(n integer) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  total numeric;
BEGIN
  -- número de órdenes posibles de administración
  SELECT (n::bigint
          !) INTO total;
  RETURN total::text;
END $$;

CREATE FUNCTION clinica.combinaciones_turnos(p_n integer) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  r text;
BEGIN
  EXECUTE format('SELECT (%s %s::int8)::text', repeat('!', 2), p_n) INTO r;
  RETURN r;
END $$;

CREATE FUNCTION clinica.combinaciones_guardias(p_n integer) RETURNS text
LANGUAGE sql AS $$ SELECT factorial(p_n)::text /* antes: p_n ! */ $$;

CREATE FUNCTION clinica.zona_de_punto(p point) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT z.nombre
  FROM clinica.zonas_ambulancia z
  WHERE z.cobertura /* contiene */ ~ /* el aviso */ p
  ORDER BY z.id LIMIT 1
$$;

CREATE FUNCTION clinica.zona_de_punto_v2(p point) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT z.nombre
  FROM clinica.zonas_ambulancia z
  WHERE z.cobertura @> p
  ORDER BY z.id LIMIT 1
$$;

CREATE FUNCTION clinica.telefono_valido(t text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$ SELECT @ length(t) = 11 AND t ~ '^[0-9][0-9.-]+$' $$;

CREATE FUNCTION clinica.hora_alta(p_id integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  dia date;
BEGIN
  SELECT c.inicio INTO dia FROM clinica.citas c WHERE c.id = p_id;
  RETURN lpad(EXTRACT(hour FROM dia)::text, 2, '0') || ':00';
END $$;

CREATE FUNCTION clinica.edad_en(p_id integer, p_fecha date) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT EXTRACT(YEAR FROM age(p_fecha, nacimiento))::integer::text
  FROM clinica.pacientes WHERE id = p_id
$$;

CREATE FUNCTION clinica.marca_epoch(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT 'cita-' || EXTRACT(EPOCH FROM inicio) FROM clinica.citas WHERE id = p_id
$$;

CREATE FUNCTION clinica.limpia_identificador(t text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN regexp_replace(t, '[\w-z]', '', 'g');
END $$;

CREATE FUNCTION clinica.limpia_identificador_v2(t text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN regexp_replace(t, '[\w\-]', '', 'g');
END $$;

CREATE FUNCTION clinica.enmascara_notas(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT regexp_replace(notas, '\D', '*', 'gn') FROM clinica.citas WHERE id = p_id
$$;

CREATE FUNCTION clinica.busqueda_web(q text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT websearch_to_tsquery('simple', q)::text $$;

CREATE FUNCTION clinica.busqueda_simple(q text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT (!! plainto_tsquery('simple', q))::text $$;

CREATE FUNCTION clinica.raices_ingles(t text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT to_tsvector('english', t)::text $$;

CREATE FUNCTION clinica.garantia_protesis(p_anios text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  RETURN (date '2020-01-01' + (p_anios || ' years')::interval)::date::text;
END $$;

CREATE FUNCTION clinica.ventana_ayuno() RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT (timestamp '2024-01-10 12:00' + interval '1 day ago 2 hours')::text
$$;

CREATE FUNCTION clinica.ventana_reposo() RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT (timestamp '2024-01-10 12:00' + interval '1 day 2 hours ago')::text
$$;

CREATE FUNCTION clinica.citas_de_medico(p_medico integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE 'SELECT count(*) FROM clinica.citas c WHERE c.medico_id=' || p_medico
       || 'AND c.estado = ''atendida''' INTO n;
  RETURN n::text;
END $$;

CREATE FUNCTION clinica.primer_paciente() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  cur_pac CURSOR FOR SELECT nombre FROM clinica.pacientes ORDER BY id;
  v text;
BEGIN
  OPEN cur_pac;
  EXECUTE 'FETCH NEXT FROM cur_pac' INTO v;
  CLOSE cur_pac;
  RETURN v;
END $$;

CREATE FUNCTION clinica.segundo_paciente() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  cur_seg CURSOR FOR SELECT nombre FROM clinica.pacientes ORDER BY id;
  v text;
BEGIN
  cur_seg := 'cur_seg';
  OPEN cur_seg;
  MOVE cur_seg;
  EXECUTE 'FETCH NEXT FROM cur_seg' INTO v;
  CLOSE cur_seg;
  RETURN v;
END $$;

-- Utilidades heredadas, anteriores a que existiera nada parecido en el motor
CREATE FUNCTION public.json_value(doc jsonb, clave text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT doc ->> clave $$;

CREATE FUNCTION public.array_sort(a anyarray) RETURNS anyarray
LANGUAGE sql IMMUTABLE AS $$ SELECT array_agg(DISTINCT x ORDER BY x DESC) FROM unnest(a) x $$;

CREATE FUNCTION clinica.nombre_en_ficha(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT json_value(ficha, 'nombre') FROM clinica.pacientes WHERE id = p_id
$$;

CREATE FUNCTION clinica.peso_en_ficha(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT public.json_value(ficha, 'peso') FROM clinica.pacientes WHERE id = p_id
$$;

CREATE FUNCTION clinica.prioridades(a integer[]) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT array_sort(a)::text $$;

CREATE FUNCTION clinica.prioridades_inversas(a integer[]) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT public.array_sort(a)::text $$;

CREATE FUNCTION clinica.quien_accedio(p_id integer) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  quien text;
BEGIN
  SELECT system_user INTO quien FROM clinica.accesos WHERE id = p_id;
  RETURN coalesce(quien, 'desconocido');
END $$;

CREATE FUNCTION clinica.quien_salio(p_id integer) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT a.system_user || '/' || a.oid FROM clinica.accesos a WHERE a.id = p_id
$$;

CREATE FUNCTION clinica.borra_paciente(p_id integer) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM clinica.pacientes WHERE id = p_id;
  RETURN 'borrado';
EXCEPTION
  WHEN foreign_key_violation THEN
    RETURN 'tiene citas';
END $$;

CREATE FUNCTION clinica.borra_medico(p_id integer) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM clinica.medicos WHERE id = p_id;
  RETURN 'borrado';
EXCEPTION
  WHEN foreign_key_violation THEN
    RETURN 'tiene citas';
END $$;

CREATE FUNCTION clinica.exporta_mule(t text) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  destino constant name := 'mule' || '_' || 'internal';
BEGIN
  RETURN encode(convert(convert_to(t, 'LATIN1'), 'LATIN1', destino), 'hex');
END $$;

------------------------------------------------------------------ mantenimiento
CREATE FUNCTION mantenimiento.copia_en_caliente(etiqueta text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_start_backup(etiqueta, true, false);
  PERFORM * FROM pg_stop_backup(false, false);
  RETURN 'copia ' || etiqueta;
END $$;

CREATE FUNCTION mantenimiento.copia_segun_version(etiqueta text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF current_setting('server_version_num')::int >= 150000 THEN
    EXECUTE 'SELECT pg_backup_start($1, true)' USING etiqueta;
    EXECUTE 'SELECT * FROM pg_backup_stop(false)';
  ELSE
    EXECUTE 'SELECT pg_start_backup($1, true, false)' USING etiqueta;
    EXECUTE 'SELECT * FROM pg_stop_backup(false, false)';
  END IF;
  RETURN 'copia ' || etiqueta;
END $$;

CREATE FUNCTION mantenimiento.hay_copia() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  prefijo text := 'pg_is_in_';
  r boolean;
BEGIN
  EXECUTE 'SELECT ' || prefijo || 'backup()' INTO r;
  RETURN CASE WHEN r THEN 'en curso' ELSE 'libre' END;
END $$;

CREATE FUNCTION mantenimiento.instrucciones_copia() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  -- pg_start_backup() / pg_stop_backup() ya no se llaman desde aquí
  RAISE DEBUG 'antes se usaba pg_is_in_backup()';
  RETURN 'No use SELECT pg_start_backup(''x''): lance pg_basebackup';
END $$;

CREATE FUNCTION mantenimiento.idioma_orden() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN current_setting('LC_Collate', true) IS NULL
              THEN 'sin dato' ELSE 'orden definido' END
$$;

CREATE FUNCTION mantenimiento.columnas_en_cache(tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count("a"."attcacheoff")::text
  FROM "pg_catalog"."pg_attribute" AS "a"
  WHERE "a"."attrelid" = tabla AND "a"."attnum" > 0
$$;

CREATE FUNCTION mantenimiento.columnas_estadistica_defecto(tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count(*)::text FROM pg_attribute
  WHERE attrelid = tabla AND attnum > 0 AND attstattarget = -1
$$;

CREATE FUNCTION mantenimiento.fichero_wal(posicion pg_lsn) RETURNS text
LANGUAGE sql AS $$ SELECT substr(pg_walfile_name(posicion), 9) $$;

CREATE FUNCTION mantenimiento.restricciones(tabla regclass) RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT count(*)::text FROM pg_constraint WHERE conrelid = tabla
$$;

CREATE FUNCTION mantenimiento.checkpoints_historico() RETURNS text
LANGUAGE sql STABLE AS $$
  SELECT sum(checkpoints_timed)::text || '/' || sum(buffers_backend)::text
  FROM mantenimiento.pg_stat_bgwriter
$$;

CREATE FUNCTION mantenimiento.escapa_ruta(t text) RETURNS text
LANGUAGE plpgsql
SET escape_string_warning = off
AS $$
BEGIN
  RETURN replace(t, E'\\', '/');
END $$;

CREATE FUNCTION mantenimiento.fija_literales() RETURNS text
LANGUAGE plpgsql
SET standard_conforming_strings = on
AS $$
BEGIN
  RETURN 'C:\datos';
END $$;

CREATE FUNCTION clinica.registra_cambio() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO clinica.auditoria (tabla, accion, detalle)
  VALUES (TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME, TG_OP, to_jsonb(NEW));
  RETURN NEW;
END $$;

CREATE TRIGGER citas_auditoria AFTER INSERT OR UPDATE ON clinica.citas
FOR EACH ROW EXECUTE PROCEDURE clinica.registra_cambio();

CREATE PROCEDURE clinica.confirma_cita(p_id integer, INOUT resultado text)
LANGUAGE plpgsql AS $$
BEGIN
  UPDATE clinica.citas SET estado = 'confirmada' WHERE id = p_id;
  resultado := CASE WHEN FOUND THEN 'confirmada' ELSE 'no existe' END;
END $$;

------------------------------------------------------------------ informes
CREATE VIEW informes.agenda_por_hora AS
  SELECT EXTRACT(HOUR FROM inicio) AS hora, count(*) AS citas
  FROM clinica.citas GROUP BY 1;

CREATE VIEW informes.actividad_escritor AS
  SELECT b.checkpoints_timed AS programados, b.checkpoints_req AS solicitados
  FROM pg_stat_bgwriter b;

CREATE VIEW informes.abreviaturas_horarias AS
  SELECT abbrev FROM pg_timezone_abbrevs WHERE abbrev = 'UTC';

CREATE MATERIALIZED VIEW informes.facturacion AS
  SELECT m.nombre AS medico, sum(f.base + f.iva) AS total
  FROM clinica.facturas f
  JOIN clinica.citas c ON c.id = f.cita_id
  JOIN clinica.medicos m ON m.id = c.medico_id
  GROUP BY m.nombre;

CREATE UNIQUE INDEX facturacion_medico_idx ON informes.facturacion (medico);
