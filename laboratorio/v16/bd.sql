-- Base de laboratorio para PostgreSQL 16: gestión académica de un colegio.
-- Se carga como superusuario postgres en una base vacía llamada "laboratorio".
SET client_min_messages = warning;

CREATE SCHEMA colegio;
CREATE EXTENSION btree_gist;
CREATE EXTENSION adminpack;

DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'lab_secretaria') THEN
        CREATE ROLE lab_secretaria NOLOGIN;
    END IF;
END $$;

CREATE COLLATION colegio.sin_mayusculas (provider = icu, locale = 'und-u-ks-level2', deterministic = false);

-- ---------------------------------------------------------------- Tablas

CREATE TABLE colegio.cursos (
    codigo text PRIMARY KEY,
    nombre text NOT NULL,
    plazas int NOT NULL
);

CREATE TABLE colegio.alumnos (
    id         int PRIMARY KEY,
    nombre     text NOT NULL,
    nacimiento date NOT NULL,
    curso      text REFERENCES colegio.cursos (codigo),
    datos      jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE colegio.notas (
    alumno_id  int NOT NULL REFERENCES colegio.alumnos (id),
    asignatura text NOT NULL,
    parciales  int[] NOT NULL,
    PRIMARY KEY (alumno_id, asignatura)
);

-- El código de aula no distingue mayúsculas; la tabla de horarios sí lo hace.
CREATE TABLE colegio.aulas (
    codigo text COLLATE colegio.sin_mayusculas PRIMARY KEY,
    planta int NOT NULL
);
CREATE TABLE colegio.horarios (
    id   int PRIMARY KEY,
    aula text,
    dia  int NOT NULL,
    CONSTRAINT horarios_aula_fk FOREIGN KEY (aula) REFERENCES colegio.aulas (codigo)
);
CREATE TABLE colegio.incidencias_aula (
    id   int PRIMARY KEY,
    aula text COLLATE colegio.sin_mayusculas REFERENCES colegio.aulas (codigo),
    nota text
);

-- Un mismo equipo no puede prestarse dos veces a la vez.
CREATE TABLE colegio.prestamos_equipos (
    id      int PRIMARY KEY,
    ip      inet NOT NULL,
    periodo daterange NOT NULL,
    CONSTRAINT prestamos_equipos_solape EXCLUDE USING gist (ip WITH =, periodo WITH &&)
);
CREATE TABLE colegio.prestamos_libros (
    id      int PRIMARY KEY,
    libro   int NOT NULL,
    periodo daterange NOT NULL,
    CONSTRAINT prestamos_libros_solape EXCLUDE USING gist (libro WITH =, periodo WITH &&)
);

CREATE TABLE colegio.matriculas (
    id        int PRIMARY KEY,
    alumno_id int NOT NULL,
    grabada_por text
);
CREATE TABLE colegio.auditoria (
    id     int GENERATED ALWAYS AS IDENTITY,
    origen text NOT NULL,
    quien  text NOT NULL
);

-- Medidas propias, con nombres heredados de las vistas del sistema.
CREATE TABLE colegio.pg_stat_io (
    dia      date PRIMARY KEY,
    reads    bigint NOT NULL,
    op_bytes bigint NOT NULL
);
CREATE TABLE colegio.element_types (
    id             int PRIMARY KEY,
    domain_default text
);
-- Normas del centro.
CREATE TABLE colegio.rule (
    id    int PRIMARY KEY,
    texto text NOT NULL
);

-- ---------------------------------------------------------------- Datos

INSERT INTO colegio.cursos VALUES ('1A', 'Primero A', 25), ('2B', 'Segundo B', 22);
INSERT INTO colegio.alumnos VALUES
    (1, 'Irene Gil', '2012-02-11', '1A', '{"alergias":["polen"],"comedor":true}'),
    (2, 'Hugo Marín', '2011-09-30', '2B', '{"comedor":false}'),
    (3, 'Noa Vidal', '2012-07-05', '1A', '{}');
INSERT INTO colegio.notas VALUES (1, 'mates', '{7,5,9}'), (1, 'lengua', '{8,8,6}'), (2, 'mates', '{4,6,5}');
INSERT INTO colegio.aulas VALUES ('LAB1', 0), ('B12', 1);
INSERT INTO colegio.horarios VALUES (1, 'LAB1', 1), (2, 'B12', 3);
INSERT INTO colegio.incidencias_aula VALUES (1, 'lab1', 'Proyector fundido');
INSERT INTO colegio.prestamos_equipos VALUES
    (1, '10.1.0.5', '[2024-01-10,2024-01-12)'), (2, '10.1.0.5', '[2024-01-12,2024-01-15)');
INSERT INTO colegio.prestamos_libros VALUES (1, 100, '[2024-01-10,2024-01-20)'), (2, 101, '[2024-01-10,2024-01-20)');
INSERT INTO colegio.matriculas VALUES (1, 1, 'inicio');
INSERT INTO colegio.pg_stat_io VALUES ('2024-01-10', 12, 8192);
INSERT INTO colegio.element_types VALUES (1, 'sin definir');
INSERT INTO colegio.rule VALUES (1, 'No correr por los pasillos');

-- ---------------------------------------------------------------- Gestión académica

CREATE FUNCTION colegio.nota_media(p_alumno int, p_asignatura text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT round(avg(x), 2)::text FROM colegio.notas n, unnest(n.parciales) x
     WHERE n.alumno_id = p_alumno AND n.asignatura = p_asignatura
$$;

CREATE PROCEDURE colegio.cambiar_curso(p_alumno int, p_curso text)
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE colegio.alumnos SET curso = p_curso WHERE id = p_alumno;
END $$;

CREATE VIEW colegio.v_alumnos_por_curso AS
    SELECT c.codigo, count(a.id) AS alumnos
      FROM colegio.cursos c LEFT JOIN colegio.alumnos a ON a.curso = c.codigo
     GROUP BY c.codigo;

CREATE MATERIALIZED VIEW colegio.mv_medias AS
    SELECT n.alumno_id, n.asignatura, avg(x) AS media
      FROM colegio.notas n, unnest(n.parciales) x
     GROUP BY n.alumno_id, n.asignatura;
CREATE UNIQUE INDEX mv_medias_idx ON colegio.mv_medias (alumno_id, asignatura);

CREATE FUNCTION colegio.json_exists(p_doc jsonb, p_clave text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$ SELECT p_doc ? p_clave $$;

CREATE FUNCTION colegio.tiene_alergias(p_alumno int) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = colegio, public AS $$
DECLARE
    v boolean;
BEGIN
    SELECT json_exists (datos, 'alergias tipo') OR json_exists(datos, 'alergias')
      INTO v FROM alumnos WHERE id = p_alumno;
    RETURN v::text;
END $$;

CREATE FUNCTION colegio.usa_comedor(p_alumno int) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT colegio.json_exists(datos, 'comedor')::text FROM colegio.alumnos WHERE id = p_alumno
$$;

-- Ordena de mayor a menor: así salen las notas en el boletín.
CREATE FUNCTION colegio.array_sort(p anyarray) RETURNS anyarray
LANGUAGE sql IMMUTABLE AS $$ SELECT array_agg(x ORDER BY x DESC) FROM unnest(p) x $$;

CREATE FUNCTION colegio.boletin(p_alumno int, p_asignatura text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = colegio, public AS $$
DECLARE
    v int[];
BEGIN
    SELECT array_sort(parciales) INTO v FROM notas WHERE alumno_id = p_alumno AND asignatura = p_asignatura;
    RETURN array_to_string(v, ' ');
END $$;

-- Invierte una lista de enteros.
CREATE FUNCTION colegio.array_reverse(p int[]) RETURNS int[]
LANGUAGE sql IMMUTABLE AS $$ SELECT array_agg(x * 10 ORDER BY o DESC) FROM unnest(p) WITH ORDINALITY u(x, o) $$;

CREATE FUNCTION colegio.boletin_sobre_cien(p_alumno int, p_asignatura text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = colegio, public AS $$
DECLARE
    v int[];
BEGIN
    SELECT array_reverse(parciales) INTO v FROM notas WHERE alumno_id = p_alumno AND asignatura = p_asignatura;
    RETURN array_to_string(v, ' ');
END $$;

CREATE FUNCTION colegio.plazo_reclamacion(p_fin timestamp) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_margen text := '5 days';
BEGIN
    RETURN to_char(p_fin + (v_margen || ' ago' || ' 12 hours')::interval, 'YYYY-MM-DD HH24:MI');
END $$;

CREATE FUNCTION colegio.plazo_reclamacion_nuevo(p_fin timestamp) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_margen text := '5 days';
BEGIN
    RETURN to_char(p_fin + (v_margen || ' 12 hours' || ' ago')::interval, 'YYYY-MM-DD HH24:MI');
END $$;

CREATE FUNCTION colegio.trimestre_desfase(p interval) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT 'T' || extract(quarter FROM p)::text $$;

CREATE FUNCTION colegio.trimestre_fecha(p date) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT 'T' || extract(quarter FROM p)::text $$;

CREATE FUNCTION colegio.clase_en_linea_utc(p_hora text) RETURNS text
LANGUAGE plpgsql STABLE SET timezone = 'Asia/Kolkata' AS $$
BEGIN
    -- El profesor invitado da la hora con la abreviatura de su país.
    RETURN to_char((p_hora || ' ' || 'IST')::timestamptz AT TIME ZONE 'UTC', 'HH24:MI');
END $$;

CREATE FUNCTION colegio.clase_en_linea_utc_zona(p_hora text) RETURNS text
LANGUAGE plpgsql STABLE SET timezone = 'Asia/Kolkata' AS $$
BEGIN
    -- IST es ambiguo, por eso se escribe la zona completa.
    RETURN to_char((p_hora || ' Asia/Kolkata')::timestamptz AT TIME ZONE 'UTC', 'HH24:MI');
END $$;

CREATE FUNCTION colegio.alumnos_curso_json(p_curso text) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    SELECT JSON_ARRAY(SELECT nombre FROM colegio.alumnos WHERE curso = p_curso ORDER BY id) INTO v;
    RETURN coalesce(v, 'curso vacío');
END $$;

CREATE FUNCTION colegio.alumnos_curso_json_seguro(p_curso text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT coalesce(JSON_ARRAY(SELECT nombre FROM colegio.alumnos WHERE curso = p_curso ORDER BY id)::text, '[]')
$$;

CREATE FUNCTION colegio.indexar_texto_neerlandes(p text) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT to_tsvector('dutch', p)::text $$;

CREATE FUNCTION colegio.indexar_texto_simple(p text) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT to_tsvector('simple', p)::text $$;

-- ---------------------------------------------------------------- Matrículas y auditoría

CREATE FUNCTION colegio.auditar() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER AS $$
BEGIN
    INSERT INTO colegio.auditoria (origen, quien) VALUES (TG_NAME, current_user);
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER matriculas_diferida AFTER INSERT ON colegio.matriculas
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION colegio.auditar();
CREATE TRIGGER matriculas_borrado AFTER DELETE ON colegio.matriculas
    FOR EACH ROW EXECUTE FUNCTION colegio.auditar();

GRANT USAGE ON SCHEMA colegio TO lab_secretaria;
GRANT SELECT, INSERT, DELETE ON colegio.matriculas, colegio.auditoria TO lab_secretaria;

CREATE FUNCTION colegio.matricular_como_secretaria() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v text;
BEGIN
    SET LOCAL ROLE lab_secretaria;
    INSERT INTO colegio.matriculas VALUES (900, 2, 'secretaría');
    RESET ROLE;
    SET CONSTRAINTS ALL IMMEDIATE;
    SELECT quien INTO v FROM colegio.auditoria WHERE origen = 'matriculas_diferida' ORDER BY id DESC LIMIT 1;
    DELETE FROM colegio.matriculas WHERE id = 900;
    RETURN v;
END $$;

CREATE FUNCTION colegio.baja_como_secretaria() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v text;
BEGIN
    INSERT INTO colegio.matriculas VALUES (901, 2, 'prueba');
    SET LOCAL ROLE lab_secretaria;
    DELETE FROM colegio.matriculas WHERE id = 901;
    RESET ROLE;
    SELECT quien INTO v FROM colegio.auditoria WHERE origen = 'matriculas_borrado' ORDER BY id DESC LIMIT 1;
    RETURN v;
END $$;

CREATE FUNCTION colegio.ampliar_curso(p_codigo text, p_mas int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v int;
BEGIN
    UPDATE colegio.cursos AS new SET plazas = new.plazas + p_mas
     WHERE new.codigo = p_codigo
    RETURNING new.plazas INTO v;
    RETURN (v >= p_mas)::text;
END $$;

-- ---------------------------------------------------------------- Mantenimiento del servidor

CREATE FUNCTION colegio.dominios_con_defecto() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    EXECUTE 'SELECT count(' || quote_ident('domain_default') || ') FROM information_schema . "element_types"'
       INTO v;
    RETURN v::text;
END $$;

CREATE FUNCTION colegio.tipos_propios() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    EXECUTE 'SELECT max(domain_default) FROM colegio.element_types' INTO v;
    RETURN v;
END $$;

CREATE FUNCTION colegio.idioma_base() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    SELECT d."daticulocale" INTO v FROM pg_database d WHERE d.datname = current_database();
    RETURN coalesce(v, 'libc');
END $$;

CREATE FUNCTION colegio.borrar_exportacion(p_fichero text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    RETURN pg_catalog . pg_file_unlink ( p_fichero )::text;
END $$;

CREATE FUNCTION colegio.checkpoints_programados() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT (pg_stat_get_bgwriter_timed_checkpoints() >= 0)::text $$;

CREATE FUNCTION colegio.escrituras_wal() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v numeric;
    v_col text;
    v_suma numeric := 0;
BEGIN
    FOREACH v_col IN ARRAY ARRAY['write', 'sync'] LOOP
        EXECUTE format('SELECT %I::numeric FROM pg_stat_wal', 'wal_' || v_col) INTO v;
        v_suma := v_suma + v;
    END LOOP;
    RETURN (v_suma >= 0)::text;
END $$;

CREATE FUNCTION colegio.lectura_disco() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v numeric;
BEGIN
    SELECT sum(io.reads * io
               -- tamaño de cada operación
               .OP_BYTES)
      INTO v
      FROM pg_stat_io io;
    RETURN (coalesce(v, 0) >= 0)::text;
END $$;

CREATE FUNCTION colegio.lectura_disco_dia(p_dia date) RETURNS text
LANGUAGE sql STABLE AS $$ SELECT (reads * op_bytes)::text FROM colegio.pg_stat_io WHERE dia = p_dia $$;

CREATE FUNCTION colegio.lectura_disco_portable() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v numeric;
    v_expr text := 'reads * op_bytes';
BEGIN
    IF current_setting('server_version_num')::int / 10000 > 17 THEN
        v_expr := 'read_bytes';
    END IF;
    EXECUTE 'SELECT sum(' || v_expr || ') FROM pg_catalog.pg_stat_io' INTO v;
    RETURN (coalesce(v, 0) >= 0)::text;
END $$;

CREATE VIEW colegio.v_memoria_sesion AS
    SELECT name AS contexto, parent AS padre, total_bytes FROM pg_backend_memory_contexts;

CREATE FUNCTION colegio.revisar_cache_columnas() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    r pg_attribute%ROWTYPE;
    n int := 0;
BEGIN
    FOR r IN SELECT * FROM pg_attribute WHERE attrelid = 'colegio.alumnos'::regclass AND attnum > 0 LOOP
        IF r.attcacheoff = -1 THEN
            n := n + 1;
        END IF;
    END LOOP;
    RETURN n::text;
END $$;

CREATE FUNCTION colegio.dar_permisos_normas() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_permiso text;
BEGIN
    FOREACH v_permiso IN ARRAY '{select,rule,trigger}'::text[] LOOP
        EXECUTE format('GRANT %s ON TABLE colegio.cursos TO lab_secretaria', v_permiso);
    END LOOP;
    RETURN 'permisos dados';
END $$;

CREATE FUNCTION colegio.publicar_normas() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE 'GRANT SELECT ON colegio.rule TO lab_secretaria';
    RETURN 'normas publicadas';
END $$;

CREATE FUNCTION colegio.crear_carga_notas() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE $q$
        CREATE   unlogged
          TABLE colegio.carga_notas (alumno int, trimestre int)
          PARTITION
             BY LIST (trimestre)
    $q$;
    DROP TABLE colegio.carga_notas;
    RETURN 'tabla de carga probada';
END $$;

CREATE FUNCTION colegio.crear_carga_faltas() RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
    -- Sin PARTITION BY: aquí no compensa repartir los datos.
    CREATE UNLOGGED TABLE colegio.carga_faltas (alumno int, dia date);
    DROP TABLE colegio.carga_faltas;
    RETURN 'tabla de carga probada';
END $$;

CREATE FUNCTION colegio.leer_acta_antigua(p text) RETURNS text
LANGUAGE sql IMMUTABLE SET standard_conforming_strings TO off
AS $$ SELECT replace(p, '|', ' ') $$;

CREATE FUNCTION colegio.leer_acta_nueva(p text) RETURNS text
LANGUAGE sql IMMUTABLE SET standard_conforming_strings TO on
AS $$ SELECT replace(p, E'\\', '/') $$;

CREATE FUNCTION colegio.errores_replica() RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v bigint;
BEGIN
    EXECUTE 'SELECT coalesce(sum("sync' || '_error' || '_count"), 0) FROM pg_stat_subscription_stats' INTO v;
    RETURN v::text;
END $$;

CREATE FUNCTION colegio.codificar_para_archivo(p text) RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT encode(convert(convert_to(p, 'LATIN1'), 'LATIN1', 'mule_internal'), 'hex')
$$;

CREATE FUNCTION colegio.filas_reales(p_consulta text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_linea text;
BEGIN
    FOR v_linea IN EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) ' || p_consulta LOOP
        RETURN substring(v_linea FROM 'rows=([0-9.]+)');
    END LOOP;
END $$;

CREATE FUNCTION colegio.plan_de(p_consulta text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_linea text;
BEGIN
    -- Sin ANALYZE no aparecen filas reales ni BUFFERS.
    FOR v_linea IN EXECUTE 'EXPLAIN (COSTS OFF) ' || p_consulta LOOP
        RETURN v_linea;
    END LOOP;
END $$;

CREATE FUNCTION colegio.uso_slru() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT 'cachés: ' || count(*) FROM pg_stat_slru WHERE name IN ('Xact', 'Subtrans', 'MultiXactOffset')
$$;

CREATE FUNCTION colegio.capacidad_bloqueos() RETURNS text
LANGUAGE sql STABLE AS $$
    SELECT (current_setting('max_locks_per_transaction')::int
            * current_setting('max_connections')::int)::text
$$;

CREATE FUNCTION colegio.umbral_instantaneas() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT coalesce(current_setting('old_snapshot_threshold', true), '-1') $$;

CREATE FUNCTION colegio.ayuda_migracion() RETURNS text
LANGUAGE plpgsql STABLE AS $$
BEGIN
    /* Notas del administrador:
         SELECT op_bytes FROM pg_stat_io;  -- /* desapareció */
         SELECT wal_write FROM pg_stat_wal; */
    RETURN 'Revise attcacheoff, GRANT RULE y pg_file_unlink() antes de actualizar';
END $$;

CREATE INDEX alumnos_datos_idx ON colegio.alumnos USING gin (datos);
CREATE INDEX alumnos_mes_idx ON colegio.alumnos (extract(month FROM nacimiento));
