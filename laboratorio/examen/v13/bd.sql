-- Red municipal de bibliotecas - esquema completo
SET client_encoding = 'UTF8';
SET client_min_messages = warning;

CREATE EXTENSION IF NOT EXISTS hstore;
CREATE EXTENSION IF NOT EXISTS unaccent;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA informes;
CREATE SCHEMA sistema;

CREATE TEXT SEARCH CONFIGURATION public.es_biblioteca (COPY = pg_catalog.spanish);
ALTER TEXT SEARCH CONFIGURATION public.es_biblioteca
    ALTER MAPPING FOR hword, hword_part, word WITH public.unaccent, pg_catalog.spanish_stem;

CREATE DOMAIN public.tipo_email AS varchar(120) CHECK (VALUE ~ '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$');
CREATE TYPE public.estado_ejemplar AS ENUM ('disponible', 'prestado', 'reparacion', 'baja');

CREATE TABLE public.biblioteca (
    id serial PRIMARY KEY,
    nombre varchar(80) NOT NULL,
    barrio varchar(60),
    aforo integer DEFAULT 50 CHECK (aforo > 0)
) WITH (OIDS = FALSE);

CREATE TABLE public.autor (
    id serial PRIMARY KEY,
    nombre varchar(120) NOT NULL,
    pais char(2)
);

CREATE TABLE public.libro (
    id serial PRIMARY KEY,
    isbn varchar(17) UNIQUE,
    titulo varchar(200) NOT NULL,
    autor_id integer NOT NULL REFERENCES public.autor (id) ON DELETE RESTRICT,
    anio integer,
    materias text[] DEFAULT '{}',
    atributos hstore DEFAULT '',
    ficha json,
    resumen text,
    buscador tsvector
);

CREATE TABLE public.ejemplar (
    id serial PRIMARY KEY,
    libro_id integer NOT NULL REFERENCES public.libro (id),
    biblioteca_id integer NOT NULL REFERENCES public.biblioteca (id),
    signatura varchar(30) NOT NULL,
    estado public.estado_ejemplar NOT NULL DEFAULT 'disponible',
    precio numeric(8,2)
);

CREATE TABLE public.lector (
    id serial PRIMARY KEY,
    carnet varchar(12) NOT NULL UNIQUE,
    nombre varchar(120) NOT NULL,
    email public.tipo_email,
    fecha_nacimiento date,
    fecha_alta timestamp without time zone NOT NULL DEFAULT now(),
    activo boolean NOT NULL DEFAULT true,
    observaciones text
);

CREATE TABLE public.prestamo (
    id serial PRIMARY KEY,
    ejemplar_id integer NOT NULL REFERENCES public.ejemplar (id),
    lector_id integer NOT NULL REFERENCES public.lector (id),
    prestado_en timestamp without time zone NOT NULL,
    vence date NOT NULL,
    devuelto_en timestamp without time zone,
    renovaciones smallint NOT NULL DEFAULT 0
);

CREATE TABLE public.sancion (
    id serial PRIMARY KEY,
    lector_id integer NOT NULL REFERENCES public.lector (id) ON DELETE CASCADE,
    importe numeric(8,2) NOT NULL,
    motivo text,
    pagada boolean DEFAULT false
);

CREATE TABLE public.sesion_sala (
    id serial PRIMARY KEY,
    biblioteca_id integer NOT NULL REFERENCES public.biblioteca (id),
    lector_id integer REFERENCES public.lector (id),
    inicio timestamp without time zone NOT NULL,
    fin timestamp without time zone NOT NULL
);

CREATE TABLE public.parametro (
    clave varchar(50) PRIMARY KEY,
    valor text NOT NULL
);

CREATE TABLE public.auditoria (
    id bigserial PRIMARY KEY,
    tabla text,
    accion text,
    usuario text,
    fecha timestamp with time zone DEFAULT now(),
    antes hstore,
    despues hstore
);

CREATE TABLE sistema.historico_bd AS
    SELECT now() AS capturado_en, * FROM pg_stat_database WITH NO DATA;

-- ---------------------------------------------------------------------
-- Datos
-- ---------------------------------------------------------------------
INSERT INTO biblioteca (nombre, barrio, aforo) VALUES
 ('Central', 'Centro', 220), ('Los Olivos', 'Norte', 80), ('Puerto', 'Marina', 60);

INSERT INTO autor (nombre, pais) VALUES
 ('Miguel de Cervantes', 'ES'), ('Benito Pérez Galdós', 'ES'), ('Emilia Pardo Bazán', 'ES'),
 ('Jorge Luis Borges', 'AR'), ('Rosalía de Castro', 'ES'), ('Autor sin obra', 'ES');

INSERT INTO libro (isbn, titulo, autor_id, anio, materias, atributos, ficha, resumen) VALUES
 ('978-84-376-0494-7', 'Don Quijote de la Mancha', 1, 1605, '{novela,clásicos}', 'idioma=>es, tapa=>dura', '{"editorial":"Cátedra","paginas":1100,"edicion":"2005"}', 'Las aventuras de un hidalgo'),
 ('978-84-206-0000-1', 'Novelas ejemplares', 1, 1613, '{novela}', 'idioma=>es, tapa=>blanda', '{"editorial":"Alianza","paginas":540}', 'Colección de novelas cortas'),
 ('978-84-206-0000-2', 'Fortunata y Jacinta', 2, 1887, '{novela,realismo}', 'idioma=>es, tapa=>dura', '{"editorial":"Alianza","paginas":980}', 'Historia de dos casadas en Madrid'),
 ('978-84-206-0000-3', 'Los pazos de Ulloa', 3, 1886, '{novela,naturalismo}', 'idioma=>es, tapa=>blanda', '{"editorial":"Austral","paginas":400}', 'La decadencia de un pazo gallego'),
 ('978-84-206-0000-4', 'Ficciones', 4, 1944, '{cuento}', 'idioma=>es, tapa=>blanda', '{"editorial":"Emecé","paginas":220}', 'Laberintos y espejos'),
 ('978-84-206-0000-5', 'Follas novas', 5, 1880, '{poesía}', 'idioma=>gl, tapa=>dura', '{"editorial":"Galaxia","paginas":300}', 'Poemas de la emigración'),
 ('978-84-206-0000-6', 'Manual de restauración de libros', 3, 1999, '{técnico}', 'idioma=>es, tapa=>dura', '{"editorial":"Trea","paginas":180}', 'Guía de encuadernación y restauración');

INSERT INTO ejemplar (libro_id, biblioteca_id, signatura, estado, precio)
SELECT l.id, b.id, 'N-' || l.id || '-' || b.id,
       (CASE WHEN (l.id + b.id) % 5 = 0 THEN 'reparacion' WHEN (l.id + b.id) % 3 = 0 THEN 'prestado' ELSE 'disponible' END)::estado_ejemplar,
       10 + l.id * 1.5
FROM libro l CROSS JOIN biblioteca b ORDER BY l.id, b.id;

INSERT INTO lector (carnet, nombre, email, fecha_nacimiento, fecha_alta, observaciones)
SELECT 'L' || lpad(g::text, 6, '0'),
       (ARRAY['Ana Ruiz','Luis Gómez','Marta Peña','Íñigo Núñez','Carmen Díaz'])[1 + g % 5] || ' ' || g,
       'lector' || g || '@correo.example', date '1960-01-15' + g * 700, timestamp '2018-01-01 09:00' + g * interval '3 days 5 hours',
       CASE WHEN g % 4 = 0 THEN 'Avisar por teléfono' END
FROM generate_series(1, 30) g;

INSERT INTO prestamo (ejemplar_id, lector_id, prestado_en, vence, devuelto_en, renovaciones)
SELECT 1 + g % 21, 1 + g % 30, timestamp '2021-01-04 10:00' + g * interval '1 day 37 minutes',
       date '2021-01-19' + g, CASE WHEN g % 4 <> 0 THEN timestamp '2021-01-04 10:00' + g * interval '1 day 37 minutes' + (5 + g % 20) * interval '1 day' END,
       g % 3
FROM generate_series(1, 60) g;

INSERT INTO sancion (lector_id, importe, motivo, pagada) VALUES
 (1, 3.50, 'Retraso', false), (1, 12.00, 'Pérdida', true), (4, 1.25, 'Retraso', false), (9, 6.00, 'Deterioro', false);

INSERT INTO sesion_sala (biblioteca_id, lector_id, inicio, fin) VALUES
 (1, 1, '2021-03-01 10:00:00', '2021-03-01 10:02:30'),
 (1, 2, '2021-03-01 11:00:00', '2021-03-01 12:40:00'),
 (2, 3, '2021-03-02 09:15:00', '2021-03-02 11:15:00'),
 (3, 4, '2021-03-02 17:00:00', '2021-03-02 18:10:00');

INSERT INTO parametro VALUES ('dias_prestamo', '15'), ('max_prestamos', '5'), ('multa_dia', '0.25'), ('correo_avisos', 'avisos@biblioteca.example');

-- ---------------------------------------------------------------------
-- Funciones de catálogo
-- ---------------------------------------------------------------------
CREATE AGGREGATE public.acumular(anyelement) (
    SFUNC = array_append,
    STYPE = anyarray,
    INITCOND = '{}'
);

CREATE FUNCTION public.concatenar_coma(text, text) RETURNS text
    LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN $1 IS NULL OR $1 = '' THEN $2 WHEN $2 IS NULL THEN $1 ELSE $1 || ', ' || $2 END
$$;

CREATE AGGREGATE public.lista_comas(text) (
    SFUNC = public.concatenar_coma,
    STYPE = text,
    INITCOND = ''
);

CREATE OR REPLACE FUNCTION public.parametro(p_clave varchar) RETURNS text
    LANGUAGE sql STABLE AS $$ SELECT valor FROM public.parametro WHERE clave = $1 $$;

CREATE OR REPLACE FUNCTION public.json_value(p_doc json, p_campo text) RETURNS text
    LANGUAGE sql IMMUTABLE AS $$ SELECT p_doc ->> p_campo $$;

CREATE OR REPLACE FUNCTION public.libro_actualiza_buscador() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    NEW.buscador := setweight(to_tsvector('public.es_biblioteca', coalesce(NEW.titulo, '')), 'A')
                 || setweight(to_tsvector('public.es_biblioteca', coalesce(NEW.resumen, '')), 'B');
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_libro_buscador BEFORE INSERT OR UPDATE ON public.libro
    FOR EACH ROW EXECUTE PROCEDURE public.libro_actualiza_buscador();

UPDATE public.libro SET titulo = titulo;

CREATE OR REPLACE FUNCTION public.buscar_libros(p_texto text) RETURNS integer
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_total integer;
BEGIN
    SELECT count(*) INTO v_total
      FROM libro
     WHERE buscador @@ plainto_tsquery('public.es_biblioteca', p_texto);
    RETURN v_total;
END;
$$;

CREATE OR REPLACE FUNCTION public.editorial_de(p_isbn varchar) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_ficha json;
    v_editorial text;
BEGIN
    SELECT ficha INTO v_ficha FROM libro WHERE isbn = p_isbn;
    IF NOT FOUND THEN
        RETURN 'DESCONOCIDO';
    END IF;
    v_editorial := json_value(v_ficha, 'editorial');
    RETURN upper(v_editorial);
END;
$$;

CREATE OR REPLACE FUNCTION public.paginas_de(p_isbn varchar) RETURNS integer
    LANGUAGE sql STABLE AS $$
    SELECT (ficha ->> 'paginas')::integer FROM public.libro WHERE isbn = $1
$$;

CREATE OR REPLACE FUNCTION public.libros_con_atributo(p_clave text, p_valor text) RETURNS integer
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    n integer;
BEGIN
    SELECT count(*) INTO n FROM libro WHERE atributos @ hstore(p_clave, p_valor);
    RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION public.libros_tapa(p_tapa text) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v text;
BEGIN
    SELECT string_agg(titulo, '; ' ORDER BY titulo) INTO v
      FROM libro WHERE atributos @> hstore('tapa', p_tapa);
    RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION public.anadir_materia(p_libro integer, p_materia text) RETURNS text
    LANGUAGE plpgsql AS $$
DECLARE
    v_materias text[];
BEGIN
    SELECT materias INTO v_materias FROM libro WHERE id = p_libro;
    IF NOT (p_materia = ANY (v_materias)) THEN
        v_materias := array_append(v_materias, p_materia);
        UPDATE libro SET materias = v_materias WHERE id = p_libro;
    END IF;
    RETURN array_to_string(v_materias, ',');
END;
$$;

CREATE OR REPLACE FUNCTION public.titulos_por_autor(p_autor integer) RETURNS text
    LANGUAGE sql STABLE AS $$
    SELECT public.lista_comas(titulo ORDER BY anio)
      FROM public.libro WHERE autor_id = $1
$$;

CREATE OR REPLACE FUNCTION public.listar_catalogo(p_orden text, p_limite integer, p_pagina integer) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_sql text;
    v_fila record;
    v_res text := '';
BEGIN
    IF p_orden NOT IN ('titulo', 'anio', 'isbn') THEN
        RAISE EXCEPTION 'Orden no permitido: %', p_orden;
    END IF;
    v_sql := 'SELECT titulo FROM libro ORDER BY ' || p_orden || ' LIMIT ' || p_limite || 'OFFSET ' || (p_pagina - 1) * p_limite;
    FOR v_fila IN EXECUTE v_sql LOOP
        v_res := v_res || v_fila.titulo || '|';
    END LOOP;
    RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION public.listar_lectores(p_filtro text, p_limite integer, p_desde integer) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_res text;
BEGIN
    EXECUTE 'SELECT string_agg(carnet, '','') FROM (SELECT carnet FROM lector WHERE nombre ILIKE $1 ORDER BY id LIMIT '
         || p_limite || ' OFFSET ' || p_desde || ') t'
       INTO v_res USING '%' || p_filtro || '%';
    RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION public.borrar_autor(p_autor integer) RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM autor WHERE id = p_autor;
    IF NOT FOUND THEN
        RETURN 'No existe el autor';
    END IF;
    RETURN 'Autor eliminado';
EXCEPTION
    WHEN foreign_key_violation THEN
        RETURN 'El autor tiene libros en el catálogo';
END;
$$;

CREATE OR REPLACE FUNCTION public.borrar_biblioteca(p_id integer) RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM biblioteca WHERE id = p_id;
    RETURN 'Biblioteca eliminada';
EXCEPTION
    WHEN foreign_key_violation THEN
        RETURN 'La biblioteca tiene ejemplares';
END;
$$;

-- ---------------------------------------------------------------------
-- Préstamos
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.registrar_prestamo(p_ejemplar integer, p_carnet varchar, p_fecha timestamp) RETURNS integer
    LANGUAGE plpgsql AS $$
DECLARE
    v_lector lector%ROWTYPE;
    v_abiertos integer;
    v_id integer;
BEGIN
    SELECT * INTO v_lector FROM lector WHERE carnet = p_carnet FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Carnet % inexistente', p_carnet USING ERRCODE = 'no_data_found';
    END IF;
    SELECT count(*) INTO v_abiertos FROM prestamo WHERE lector_id = v_lector.id AND devuelto_en IS NULL;
    IF v_abiertos >= parametro('max_prestamos')::integer THEN
        RAISE EXCEPTION 'Límite de préstamos alcanzado';
    END IF;
    INSERT INTO prestamo (ejemplar_id, lector_id, prestado_en, vence)
    VALUES (p_ejemplar, v_lector.id, p_fecha, p_fecha::date + parametro('dias_prestamo')::integer)
    RETURNING id INTO v_id;
    UPDATE ejemplar SET estado = 'prestado' WHERE id = p_ejemplar;
    RETURN v_id;
END;
$$;

CREATE OR REPLACE PROCEDURE public.devolver_ejemplar(p_prestamo integer, p_fecha timestamp)
    LANGUAGE plpgsql AS $$
BEGIN
    UPDATE prestamo SET devuelto_en = p_fecha WHERE id = p_prestamo AND devuelto_en IS NULL;
    UPDATE ejemplar e SET estado = 'disponible' FROM prestamo p WHERE p.id = p_prestamo AND e.id = p.ejemplar_id;
    COMMIT;
END;
$$;

CREATE OR REPLACE FUNCTION public.calcular_multa(p_prestamo integer, p_hoy date) RETURNS numeric
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    r record;
    v_dias integer;
BEGIN
    SELECT vence, devuelto_en::date AS devuelto INTO r FROM prestamo WHERE id = p_prestamo;
    v_dias := coalesce(r.devuelto, p_hoy) - r.vence;
    IF v_dias <= 0 THEN
        RETURN 0;
    END IF;
    RETURN round(v_dias * parametro('multa_dia')::numeric, 2);
END;
$$;

CREATE OR REPLACE FUNCTION public.marca_sincronizacion(p_carnet varchar) RETURNS text
    LANGUAGE sql STABLE AS $$
    SELECT carnet || ':' || extract(epoch FROM fecha_alta) FROM public.lector WHERE carnet = $1
$$;

CREATE OR REPLACE FUNCTION public.marca_exportacion(p_prestamo integer) RETURNS text
    LANGUAGE sql STABLE AS $$
    SELECT id || '-' || date_part('epoch', prestado_en)::bigint FROM public.prestamo WHERE id = $1
$$;

CREATE OR REPLACE FUNCTION public.minutos_sala(p_sesion integer) RETURNS integer
    LANGUAGE sql STABLE AS $$
    SELECT round(extract(epoch FROM fin - inicio) / 60)::integer FROM public.sesion_sala WHERE id = $1
$$;

CREATE OR REPLACE FUNCTION public.uso_salas(p_dia date) RETURNS TABLE (biblioteca varchar, horas double precision)
    LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
        SELECT b.nombre, extract(epoch FROM sum(s.fin - s.inicio)) / 3600
          FROM sesion_sala s JOIN biblioteca b ON b.id = s.biblioteca_id
         WHERE s.inicio::date = p_dia
         GROUP BY b.nombre
         ORDER BY b.nombre;
END;
$$;

CREATE OR REPLACE FUNCTION public.duracion_media_prestamo() RETURNS double precision
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_dias double precision;
BEGIN
    SELECT extract(epoch FROM avg(devuelto_en - prestado_en)) / 86400 INTO v_dias FROM prestamo WHERE devuelto_en IS NOT NULL;
    RETURN round(v_dias::numeric, 2);
END;
$$;

CREATE OR REPLACE FUNCTION public.franja_vencimiento(p_prestamo integer) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_vence date;
BEGIN
    SELECT vence INTO v_vence FROM prestamo WHERE id = p_prestamo;
    IF extract(hour FROM v_vence) < 14 THEN
        RETURN 'mañana';
    END IF;
    RETURN 'tarde';
END;
$$;

CREATE OR REPLACE FUNCTION public.abrir_prestamos_vencidos(p_fecha date) RETURNS refcursor
    LANGUAGE plpgsql AS $$
DECLARE
    cur_vencidos CURSOR FOR
        SELECT p.id, l.carnet FROM prestamo p JOIN lector l ON l.id = p.lector_id
         WHERE p.devuelto_en IS NULL AND p.vence < p_fecha ORDER BY p.id;
BEGIN
    OPEN cur_vencidos;
    RETURN cur_vencidos;
END;
$$;

CREATE OR REPLACE FUNCTION public.abrir_sanciones(p_cursor refcursor) RETURNS refcursor
    LANGUAGE plpgsql AS $$
BEGIN
    OPEN p_cursor FOR SELECT * FROM sancion WHERE NOT pagada ORDER BY id;
    RETURN p_cursor;
END;
$$;

CREATE OR REPLACE FUNCTION public.sorteo_lectores(p_semilla double precision, p_ganadores integer) RETURNS text
    LANGUAGE plpgsql AS $$
DECLARE
    v_ids integer[];
    v_res text := '';
    v_pos integer;
BEGIN
    PERFORM setseed(p_semilla);
    SELECT array_agg(id ORDER BY id) INTO v_ids FROM lector WHERE activo;
    FOR i IN 1 .. p_ganadores LOOP
        v_pos := 1 + floor(random() * array_length(v_ids, 1))::integer;
        v_res := v_res || v_ids[v_pos] || ' ';
    END LOOP;
    RETURN trim(v_res);
END;
$$;

CREATE OR REPLACE FUNCTION public.pagar_sancion(p_id integer) RETURNS numeric
    LANGUAGE plpgsql AS $$
DECLARE
    v_importe numeric;
BEGIN
    UPDATE sancion SET pagada = true WHERE id = p_id RETURNING importe INTO STRICT v_importe;
    RETURN v_importe;
EXCEPTION
    WHEN no_data_found THEN
        RAISE EXCEPTION 'Sanción % no encontrada', p_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.normaliza_nombre(p_nombre text) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT lower(regexp_replace(trim(translate($1, 'ÁÉÍÓÚáéíóúñÑ', 'AEIOUaeiounN')), '\s+', ' ', 'g'))
$$;

CREATE INDEX idx_lector_nombre_norm ON public.lector (public.normaliza_nombre(nombre));
CREATE INDEX idx_libro_buscador ON public.libro USING gin (buscador);
CREATE INDEX idx_libro_titulo_trgm ON public.libro USING gin (titulo gin_trgm_ops);
CREATE INDEX idx_prestamo_abierto ON public.prestamo (lector_id) WHERE devuelto_en IS NULL;

CREATE OR REPLACE FUNCTION public.edad_lector(p_carnet varchar, p_hoy date) RETURNS integer
    LANGUAGE sql STABLE AS $$
    SELECT extract(year FROM age($2, fecha_nacimiento))::integer FROM public.lector WHERE carnet = $1
$$;

CREATE OR REPLACE FUNCTION public.firma_carnet(p_carnet varchar) RETURNS text
    LANGUAGE sql IMMUTABLE AS $$ SELECT substr(encode(digest($1 || 'biblio', 'sha1'), 'hex'), 1, 10) $$;

CREATE OR REPLACE FUNCTION public.registra_auditoria() RETURNS trigger
    LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        INSERT INTO auditoria (tabla, accion, usuario, antes) VALUES (TG_TABLE_NAME, TG_OP, session_user, hstore(OLD));
        RETURN OLD;
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO auditoria (tabla, accion, usuario, antes, despues) VALUES (TG_TABLE_NAME, TG_OP, session_user, hstore(OLD), hstore(NEW));
    ELSE
        INSERT INTO auditoria (tabla, accion, usuario, despues) VALUES (TG_TABLE_NAME, TG_OP, session_user, hstore(NEW));
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_auditoria_sancion AFTER INSERT OR UPDATE OR DELETE ON public.sancion
    FOR EACH ROW EXECUTE PROCEDURE public.registra_auditoria();

CREATE OR REPLACE FUNCTION public.importar_ficha(p_linea text) RETURNS text
    LANGUAGE plpgsql
    SET escape_string_warning = off
    AS $$
DECLARE
    v_campos text[];
BEGIN
    v_campos := string_to_array(p_linea, ';');
    IF array_length(v_campos, 1) < 3 THEN
        RETURN 'ERROR';
    END IF;
    RETURN trim(v_campos[1]) || ' / ' || initcap(trim(v_campos[2])) || ' / ' || trim(v_campos[3]);
END;
$$;

-- ---------------------------------------------------------------------
-- Sesión de la aplicación
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sistema.identificar(p_usuario text) RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('biblio-web.usuario', p_usuario, false);
    RETURN current_setting('biblio-web.usuario');
END;
$$;

CREATE OR REPLACE FUNCTION sistema.fijar_sucursal(p_id integer) RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('biblio.sucursal', p_id::text, false);
    RETURN (SELECT nombre FROM public.biblioteca WHERE id = current_setting('biblio.sucursal')::integer);
END;
$$;

-- ---------------------------------------------------------------------
-- Mantenimiento
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sistema.inventario_objetos(p_esquema text) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    r record;
    v_res text := '';
BEGIN
    FOR r IN
        SELECT c.relname, '[' || c.relkind || ']' AS tipo
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = p_esquema AND c.relkind IN ('r', 'v') ORDER BY c.relname
    LOOP
        v_res := v_res || r.relname || r.tipo || ' ';
    END LOOP;
    RETURN v_res;
END;
$$;

CREATE OR REPLACE FUNCTION sistema.describe_tabla(p_tabla text) RETURNS text
    LANGUAGE sql STABLE AS $$
    SELECT string_agg(a.attname || ':' || format_type(a.atttypid, a.atttypmod) || ':' || t.typtype::text, ', ' ORDER BY a.attnum)
      FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = $1::regclass AND a.attnum > 0 AND NOT a.attisdropped
$$;

CREATE OR REPLACE FUNCTION sistema.num_restricciones(p_tabla text) RETURNS integer
    LANGUAGE sql STABLE AS $$ SELECT count(*)::integer FROM pg_constraint WHERE conrelid = $1::regclass $$;

CREATE OR REPLACE FUNCTION sistema.puede_reindexar() RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    IF pg_is_in_backup() THEN
        RETURN 'Copia en curso, esperar';
    END IF;
    RETURN 'Adelante';
END;
$$;

CREATE OR REPLACE FUNCTION sistema.ayuda_copias() RETURNS text
    LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN 'Las copias se hacen con pg_basebackup desde el servidor; no usar pg_start_backup() a mano.';
END;
$$;

CREATE OR REPLACE FUNCTION sistema.capturar_actividad() RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO sistema.historico_bd
        SELECT now(), * FROM pg_stat_database WHERE datname = current_database();
    DELETE FROM sistema.historico_bd WHERE capturado_en < now() - interval '30 days';
    RETURN 'ok';
END;
$$;

CREATE VIEW sistema.v_checkpoints AS
    SELECT checkpoints_timed, checkpoints_req, buffers_checkpoint,
           round(100.0 * checkpoints_req / nullif(checkpoints_timed + checkpoints_req, 0), 1) AS pct_forzados
      FROM pg_stat_bgwriter;

CREATE VIEW sistema.v_sesiones AS
    SELECT datname, usename, application_name, state, wait_event_type, query_start FROM pg_stat_activity WHERE pid <> pg_backend_pid();

-- ---------------------------------------------------------------------
-- Informes
-- ---------------------------------------------------------------------
CREATE VIEW informes.v_prestamos_abiertos AS
    SELECT p.id, l.carnet, l.nombre, b.titulo, p.vence
      FROM prestamo p JOIN lector l ON l.id = p.lector_id
      JOIN ejemplar e ON e.id = p.ejemplar_id JOIN libro b ON b.id = e.libro_id
     WHERE p.devuelto_en IS NULL;

CREATE VIEW informes.v_prestamos_mes AS
    SELECT date_part('year', prestado_en) AS anio, date_part('month', prestado_en) AS mes, count(*) AS total
      FROM prestamo GROUP BY 1, 2;

CREATE MATERIALIZED VIEW informes.mv_ranking_libros AS
    SELECT l.id, l.titulo, count(p.id) AS prestamos, rank() OVER (ORDER BY count(p.id) DESC) AS puesto
      FROM public.libro l LEFT JOIN public.ejemplar e ON e.libro_id = l.id LEFT JOIN public.prestamo p ON p.ejemplar_id = e.id
     GROUP BY l.id, l.titulo;
CREATE UNIQUE INDEX mv_ranking_libros_pk ON informes.mv_ranking_libros (id);

CREATE OR REPLACE FUNCTION informes.refrescar() RETURNS text
    LANGUAGE plpgsql AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY informes.mv_ranking_libros;
    RETURN (SELECT string_agg(titulo, ',' ORDER BY titulo) FROM informes.mv_ranking_libros WHERE puesto = 1);
END;
$$;

CREATE OR REPLACE FUNCTION informes.resumen_biblioteca(p_id integer) RETURNS text
    LANGUAGE plpgsql STABLE AS $$
DECLARE
    r record;
    v_txt text := '';
BEGIN
    FOR r IN SELECT estado, count(*) AS n, sum(precio) AS valor FROM ejemplar WHERE biblioteca_id = p_id GROUP BY estado ORDER BY estado LOOP
        v_txt := v_txt || format('%s=%s (%s) ', r.estado, r.n, r.valor);
    END LOOP;
    RETURN v_txt;
END;
$$;

CREATE OR REPLACE FUNCTION informes.arbol_retrasos(p_max integer) RETURNS TABLE (tramo integer, total bigint)
    LANGUAGE sql STABLE AS $$
    WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < $1)
    SELECT t.n, count(p.id) FROM t LEFT JOIN public.prestamo p ON (p.devuelto_en::date - p.vence) = t.n GROUP BY t.n ORDER BY t.n
$$;

CREATE OR REPLACE FUNCTION informes.exportar_lector(p_carnet varchar) RETURNS json
    LANGUAGE sql STABLE AS $$
    SELECT json_build_object('carnet', carnet, 'nombre', nombre, 'alta', to_char(fecha_alta, 'YYYY-MM-DD HH24:MI'),
           'sanciones', (SELECT coalesce(json_agg(s.importe ORDER BY s.id), '[]'::json) FROM public.sancion s WHERE s.lector_id = l.id))
      FROM public.lector l WHERE carnet = $1
$$;

ANALYZE;
