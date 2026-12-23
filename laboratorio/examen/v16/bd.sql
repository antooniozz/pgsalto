-- Consorcio de transportes metropolitanos: explotación, billetaje e incidencias
set client_encoding = 'UTF8';
set client_min_messages = warning;

create extension if not exists btree_gist;
create extension if not exists unaccent;
create extension if not exists cube;
create extension if not exists earthdistance;
create extension if not exists fuzzystrmatch;
create extension if not exists intarray;

create schema explotacion;
create schema billetaje;
create schema dba;

create type explotacion.t_tipo_linea as enum ('bus', 'metro', 'tranvia');

create table explotacion.linea (
  codigo      varchar(6) primary key,
  nombre      text not null,
  tipo        explotacion.t_tipo_linea not null,
  dias        integer not null default 127,
  color       varchar(7),
  activa      boolean not null default true
);

create table explotacion.parada (
  id          serial primary key,
  nombre      text not null,
  lat         double precision not null,
  lon         double precision not null,
  servicios   integer[] not null default '{}',
  equipamiento jsonb not null default '{}'
);

create table explotacion.recorrido (
  linea       varchar(6) not null references explotacion.linea(codigo) on delete cascade,
  orden       smallint not null,
  parada_id   integer not null references explotacion.parada(id) on delete restrict,
  minutos     integer not null default 2,
  primary key (linea, orden)
);

create table explotacion.vehiculo (
  matricula   varchar(10) primary key,
  linea       varchar(6) references explotacion.linea(codigo),
  plazas      integer not null check (plazas between 10 and 900),
  alta        date not null,
  ip_abordo   inet
);

create table explotacion.turno (
  id          serial primary key,
  conductor   text not null,
  matricula   varchar(10) not null references explotacion.vehiculo(matricula),
  horario     tsrange not null,
  constraint turno_solape_ex exclude using gist (matricula with =, horario with &&)
);

create table explotacion.incidencia (
  id          serial primary key,
  linea       varchar(6) references explotacion.linea(codigo),
  fecha       timestamp not null,
  texto       text not null,
  gravedad    smallint not null default 1
);

create table billetaje.tarifa (
  id          serial primary key,
  nombre      varchar(40) not null unique,
  zonas       int4range not null,
  precio      numeric(6,2) not null
);

create table billetaje.tarjeta (
  id          serial primary key,
  numero      varchar(16) not null unique,
  tarifa_id   integer not null references billetaje.tarifa(id) on update cascade on delete restrict,
  saldo       numeric(8,2) not null default 0,
  caduca      date
);

create unlogged table billetaje.validacion (
  tarjeta_id  integer not null,
  parada_id   integer not null,
  momento     timestamp not null,
  importe     numeric(6,2) not null
) partition by range (momento);
create table billetaje.validacion_2023_t1 partition of billetaje.validacion for values from ('2023-01-01') to ('2023-04-01');
create table billetaje.validacion_2023_t2 partition of billetaje.validacion for values from ('2023-04-01') to ('2023-07-01');

create table billetaje.recarga (
  id          bigserial primary key,
  tarjeta_id  integer not null references billetaje.tarjeta(id),
  momento     timestamp not null,
  importe     numeric(6,2) not null
);

create table billetaje.carga_recargas (
  tarjeta     varchar(16) not null,
  importe     numeric(6,2) not null,
  momento     timestamp,
  constraint carga_recargas_pk primary key (tarjeta, momento),
  constraint carga_recargas_importe_ck check (importe > 0)
);

create table dba.foto_bd as select localtimestamp as tomada, d.* from pg_stat_database d with no data;

insert into explotacion.linea values
 ('L1','Estación Norte - Hospital','bus',127,'#c00000',true),
 ('L2','Circular','bus',31,'#0000c0',true),
 ('M1','Aeropuerto - Playa','metro',127,'#00c000',true),
 ('T4','Universidad - Feria','tranvia',96,'#c0c000',true),
 ('N8','Nocturno','bus',5,null,false);

insert into explotacion.parada(nombre, lat, lon, servicios, equipamiento) values
 ('Estación Norte', 39.4664, -0.3774, '{1,3,5}', '{"marquesina":true,"panel":{"modelo":"X2","lineas":4},"averias":[3,7]}'),
 ('Hospital General', 39.4650, -0.4010, '{1,5}', '{"marquesina":true,"panel":null}'),
 ('Playa', 39.4700, -0.3240, '{2}', '{"marquesina":false}'),
 ('Aeropuerto', 39.4893, -0.4816, '{1,2,3,4}', '{"marquesina":true,"panel":{"modelo":"Z9","lineas":8}}'),
 ('Universidad 2ª Fase', 39.4810, -0.3410, '{3}', '{}'),
 ('Cocheras', 39.5000, -0.4000, '{}', '{}');

insert into explotacion.recorrido values
 ('L1',1,1,0),('L1',2,5,7),('L1',3,2,9),('L2',1,1,0),('L2',2,3,12),('L2',3,1,11),
 ('M1',1,4,0),('M1',2,1,16),('M1',3,3,10),('T4',1,5,0),('T4',2,3,8);

insert into explotacion.vehiculo values
 ('1234-BBB','L1',80,'2015-03-01','10.8.0.11'),('5678-CCC','L1',85,'2019-06-15','10.8.0.12'),
 ('9012-DDD','L2',60,'2012-01-20','10.8.1.5'),('MET-001','M1',600,'2010-10-10',null),('TRV-07','T4',210,'2018-05-05','10.9.0.7');

insert into explotacion.turno(conductor, matricula, horario) values
 ('Paco Muñoz','1234-BBB','[2023-02-01 06:00,2023-02-01 14:00)'),('Inés Gil','1234-BBB','[2023-02-01 14:00,2023-02-01 22:00)'),
 ('Nadia Rahal','9012-DDD','[2023-02-01 07:00,2023-02-01 15:00)');

insert into explotacion.incidencia(linea, fecha, texto, gravedad) values
 ('L1','2023-01-10 08:12','Retraso por circulación densa en la avenida',1),
 ('L1','2023-02-11 09:40','Avería en puerta trasera, vehículo sustituido',2),
 ('M1','2023-02-20 18:05','Desalojo de la estación por humo',3),
 ('T4','2023-03-02 12:00','Corte de tensión eléctrica en el tramo de playa',2),
 ('L2','2023-03-05 07:50','Señalización de obras mal colocada',1);

insert into billetaje.tarifa(nombre, zonas, precio) values
 ('Sencillo A','[1,2)',1.50),('Bono 10 A','[1,2)',8.50),('Bono 10 AB','[1,3)',12.00),('Metropolitano','[1,5)',21.00);
insert into billetaje.tarjeta(numero, tarifa_id, saldo, caduca)
 select lpad((g*7919)::text, 10, '0'), 1 + g % 3, (g * 1.35)::numeric(8,2), date '2023-01-31' + g * 20 from generate_series(1, 40) g;
insert into billetaje.validacion
 select 1 + g % 40, 1 + g % 5, timestamp '2023-01-02 06:30' + g * interval '6 hours 17 minutes', case when g % 6 = 0 then 0 else 1.50 end from generate_series(1, 500) g;
insert into billetaje.recarga(tarjeta_id, momento, importe)
 select 1 + g % 40, timestamp '2023-01-03 10:00' + g * interval '1 day', 5 * (1 + g % 4) from generate_series(1, 90) g;

-- ==== funciones comunes ====
create or replace function public.to_bin(n integer) returns text language sql immutable strict as
$$ select right(n::bit(32)::text, 8) $$;

create or replace function public.array_sort(a anyarray) returns anyarray language sql immutable strict as
$$ select array(select x from unnest(a) x order by x desc) $$;

create or replace function public.array_contar(a anyarray) returns integer language sql immutable as
$$ select coalesce(array_length(a, 1), 0) $$;

create or replace function public.json_query(d jsonb, clave text) returns jsonb language sql immutable as
$$ select d -> clave $$;

create or replace function public.crc32(t text) returns bigint language plpgsql immutable strict as $$
declare
  crc bigint := 4294967295;
  b integer;
begin
  for i in 0 .. octet_length(t::bytea) - 1 loop
    b := get_byte(t::bytea, i);
    crc := crc # b;
    for j in 1 .. 8 loop
      crc := case when crc & 1 = 1 then (crc >> 1) # 3988292384 else crc >> 1 end;
    end loop;
  end loop;
  return crc # 4294967295;
end $$;

create or replace function public.festivo(d date) returns boolean language sql immutable as
$$ select to_char(d, 'MMDD') = any (array['0101','0106','0501','0815','1012','1101','1206','1208','1225']) $$;

-- ==== explotación ====
create or replace function explotacion.dias_servicio(p_linea varchar) returns text language plpgsql stable as $$
declare
  v_dias integer;
begin
  select dias into v_dias from explotacion.linea where codigo = p_linea;
  return to_bin(v_dias);
end $$;

create or replace function explotacion.circula(p_linea varchar, p_fecha date) returns boolean language sql stable as $$
  select activa and (dias & (1 << (extract(isodow from $2)::int - 1))) <> 0 from explotacion.linea where codigo = $1
$$;

create or replace function explotacion.servicios_parada(p_id integer) returns text language plpgsql stable as $$
declare
  v integer[];
begin
  select servicios into v from explotacion.parada where id = p_id;
  return array_to_string(array_sort(v), '-');
end $$;

create or replace function explotacion.paradas_con_servicio(p integer) returns text language sql stable as $$
  select string_agg(nombre, ', ' order by nombre) from explotacion.parada where servicios @> array[$1]
$$;

create or replace function explotacion.modelo_panel(p_id integer) returns text language plpgsql stable as $$
declare
  v_equip jsonb;
  v_panel jsonb;
begin
  select equipamiento into v_equip from explotacion.parada where id = p_id;
  v_panel := json_query(v_equip, 'panel');
  return coalesce(v_panel ->> 'modelo', 'sin panel');
end $$;

create or replace function explotacion.lineas_panel(p_id integer) returns integer language sql stable as $$
  select coalesce((equipamiento #>> '{panel,lineas}')::integer, 0) from explotacion.parada where id = $1
$$;

create or replace function explotacion.averias_json(p_id integer) returns text language sql stable as $$
  select json_array(select x.v from explotacion.parada p, jsonb_array_elements_text(p.equipamiento -> 'averias') as x(v) where p.id = $1 returning text)
$$;

create or replace function explotacion.ficha_linea(p_linea varchar) returns text language sql stable as $$
  select json_object('codigo' : codigo, 'tipo' : tipo, 'paradas' : (select count(*) from explotacion.recorrido r where r.linea = l.codigo))::text
    from explotacion.linea l where codigo = $1
$$;

create or replace function explotacion.rotulo_parada(p_id integer) returns text language sql stable as $$
  select upper(public.unaccent(nombre)) from explotacion.parada where id = $1
$$;

create or replace function explotacion.duracion_linea(p_linea varchar) returns integer language sql stable as $$
  select sum(minutos)::integer from explotacion.recorrido where linea = $1
$$;

create or replace function explotacion.distancia_paradas(a integer, b integer) returns numeric language sql stable as $$
  select round((public.earth_distance(public.ll_to_earth(p.lat, p.lon), public.ll_to_earth(q.lat, q.lon)) / 1000)::numeric, 2)
    from explotacion.parada p, explotacion.parada q where p.id = a and q.id = b
$$;

create or replace function explotacion.itinerario(p_linea varchar) returns text language plpgsql stable as $$
declare
  r record;
  v_acum integer := 0;
  v text := '';
begin
  for r in select p.nombre, x.minutos from explotacion.recorrido x join explotacion.parada p on p.id = x.parada_id where x.linea = p_linea order by x.orden loop
    v_acum := v_acum + r.minutos;
    v := v || format('%s (+%s) ', r.nombre, v_acum);
  end loop;
  return rtrim(v);
end $$;

create or replace function explotacion.eliminar_parada(p_id integer) returns text language plpgsql as $$
begin
  delete from explotacion.parada where id = p_id;
  if not found then return 'no existe'; end if;
  return 'eliminada';
exception
  when unique_violation or foreign_key_violation then
    return 'en uso por algún recorrido';
end $$;

create or replace function explotacion.asignar_turno(p_conductor text, p_matricula varchar, p_desde timestamp, p_hasta timestamp) returns text language plpgsql as $$
begin
  insert into explotacion.turno(conductor, matricula, horario) values (p_conductor, p_matricula, tsrange(p_desde, p_hasta));
  return 'asignado';
exception
  when exclusion_violation then return 'vehículo ocupado';
  when foreign_key_violation then return 'vehículo desconocido';
end $$;

create or replace function explotacion.conductor_parecido(p_nombre text) returns text language sql stable as $$
  select string_agg(distinct conductor, ',' order by conductor) from explotacion.turno where public.soundex(split_part(conductor, ' ', 1)) = public.soundex($1)
$$;

create or replace function explotacion.buscar_incidencias(p_texto text) returns text language sql stable as $$
  select coalesce(string_agg(id::text, ',' order by id), '-') from explotacion.incidencia
   where to_tsvector('spanish', public.unaccent(texto)) @@ to_tsquery('spanish', public.unaccent($1))
$$;

create or replace function explotacion.incidencias_mes(p_mes date) returns table(linea varchar, total bigint, peor smallint) language plpgsql stable as $$
begin
  return query select i.linea, count(*), max(i.gravedad) from explotacion.incidencia i
    where i.fecha >= p_mes and i.fecha < p_mes + interval '1 month' group by i.linea order by i.linea;
end $$;

create or replace function explotacion.tg_vehiculo() returns trigger language plpgsql as $$
begin
  new.matricula := upper(replace(new.matricula, ' ', '-'));
  if new.alta > date '2100-01-01' then raise exception 'fecha de alta incorrecta'; end if;
  return new;
end $$;
create trigger tg_vehiculo before insert or update on explotacion.vehiculo for each row execute function explotacion.tg_vehiculo();

create index incidencia_texto_ix on explotacion.incidencia using gin (to_tsvector('pg_catalog.spanish', texto));
create index parada_servicios_ix on explotacion.parada using gin (servicios gin__int_ops);

-- ==== billetaje ====
create or replace function billetaje.importe_dia(p_dia date) returns numeric language sql stable as $$
  select coalesce(sum(importe), 0) from billetaje.recarga where momento::date = $1
$$;

create or replace function billetaje.ingresos_tarifa() returns table(tarifa varchar, ingresos numeric) language sql stable as $$
  select t.nombre, sum(r.importe) from billetaje.tarifa t join billetaje.tarjeta j on j.tarifa_id = t.id join billetaje.recarga r on r.tarjeta_id = j.id group by t.nombre
$$;

create materialized view billetaje.mv_ingresos as
  select tarifa, ingresos from billetaje.ingresos_tarifa() with no data;

create or replace function billetaje.recargas_tarjeta(p_id integer) returns numeric language plpgsql stable as $$
declare v numeric;
begin
  select sum(importe) into v from recarga where tarjeta_id = p_id;
  return coalesce(v, 0);
end $$;

create materialized view billetaje.mv_tarjetas as
  select id, numero, billetaje.recargas_tarjeta(id) as recargado from billetaje.tarjeta with no data;

create or replace procedure billetaje.cierre_nocturno() language plpgsql as $$
begin
  set local search_path = billetaje, public;
  refresh materialized view mv_tarjetas;
end $$;

create or replace procedure billetaje.cierre_ingresos() language plpgsql as $$
begin
  set local search_path = billetaje, public;
  refresh materialized view mv_ingresos;
end $$;

create or replace function billetaje.quitar_tarifa(p_nombre text) returns text language plpgsql as $$
declare
  r record;
  n integer := 0;
  mal integer := 0;
begin
  for r in select id from billetaje.tarifa where nombre ilike p_nombre order by id loop
    begin
      delete from billetaje.tarifa where id = r.id;
      n := n + 1;
    exception when foreign_key_violation then
      mal := mal + 1;
    end;
  end loop;
  return n || ' borradas, ' || mal || ' con tarjetas';
end $$;

create or replace function billetaje.tarifa_para(p_zona integer) returns text language sql stable as $$
  select nombre from billetaje.tarifa where zonas @> $1 order by precio, id limit 1
$$;

create or replace function billetaje.codigo_control(p_numero varchar) returns text language sql stable as $$
  select numero || '/' || lpad(upper(to_hex(public.crc32(numero::text))), 8, '0') from billetaje.tarjeta where numero = $1
$$;

create or replace function billetaje.preparar_carga() returns text language plpgsql as $$
declare
  r record;
begin
  create temp table t_carga (like billetaje.carga_recargas including constraints including indexes) on commit drop;
  for r in select conname from pg_constraint where conrelid = 't_carga'::regclass order by conname loop
    execute format('alter table t_carga drop constraint %I', r.conname);
  end loop;
  insert into t_carga values ('X', 0, now());
  drop table t_carga;
  return 'preparada';
end $$;

create or replace function billetaje.preparar_simulacion(p_anio integer) returns text language plpgsql as $$
declare
  v_tabla text := 'simulacion_' || p_anio;
begin
  execute 'drop table if exists billetaje.' || v_tabla;
  execute 'create unlogged table billetaje.' || v_tabla || ' (momento date not null, viajeros integer) partition by range (momento)';
  execute format('create unlogged table billetaje.%I partition of billetaje.%I for values from (%L) to (%L)', v_tabla || '_s1', v_tabla, p_anio || '-01-01', p_anio || '-07-01');
  execute format('insert into billetaje.%I select d::date, 100 from generate_series(%L::date, %L::date, interval ''1 day'') d', v_tabla, p_anio || '-01-01', p_anio || '-01-31');
  execute 'drop table billetaje.' || v_tabla;
  return v_tabla || ' lista';
end $$;

create or replace function billetaje.leer_fichero(p_linea text) returns text language plpgsql as $$
declare
  v numeric;
begin
  perform set_config('escape_string_warning', 'off', true);
  v := substr(p_linea, 11, 6)::numeric / 100;
  return ltrim(substr(p_linea, 1, 10), '0') || ' = ' || to_char(v, 'FM9990.00');
end $$;

create or replace function billetaje.texto_validadora(p_texto text) returns text
  language plpgsql set standard_conforming_strings = off as $$
begin
  return rpad(upper(p_texto), 16, '.');
end $$;

create or replace function billetaje.texto_ticket(p_texto text, p_ancho integer default 24) returns text language plpgsql immutable as $$
begin
  return lpad(left(p_texto, p_ancho), (p_ancho + length(left(p_texto, p_ancho))) / 2, ' ');
end $$;

create or replace view billetaje.v_recargas_mes as
  select to_char(momento, 'YYYY-MM') as mes, count(*) as n, sum(importe) as total, round(avg(importe), 2) as media from billetaje.recarga group by 1;

create or replace view billetaje.v_saldo_tarifa as
  select t.nombre, count(j.id) as tarjetas, coalesce(sum(j.saldo), 0) as saldo from billetaje.tarifa t left join billetaje.tarjeta j on j.tarifa_id = t.id group by t.nombre;

-- ==== administración ====
create or replace view dba.v_escritor as
  select buffers_checkpoint, buffers_clean, buffers_backend, checkpoints_req, stats_reset from pg_stat_bgwriter;

create or replace function dba.lecturas_mb() returns text language plpgsql as $$
declare v numeric;
begin
  select sum(reads * op_bytes) / 1048576.0 into v from pg_stat_io where backend_type = 'client backend';
  return case when v >= 0 then 'medido' else 'sin datos' end;
end $$;

create or replace function dba.vaciados_en_curso() returns integer language plpgsql as $$
declare v integer := 0; r record;
begin
  for r in select pid, heap_blks_scanned, num_dead_tuples, max_dead_tuples from pg_stat_progress_vacuum loop
    v := v + 1;
    raise notice 'pid % bloque % (%/%)', r.pid, r.heap_blks_scanned, r.num_dead_tuples, r.max_dead_tuples;
  end loop;
  return v;
end $$;

create or replace function dba.foto() returns text language plpgsql as $$
begin
  insert into dba.foto_bd select localtimestamp, d.* from pg_stat_database d where d.datname = current_database();
  return 'foto guardada';
end $$;

create or replace function dba.filas_muertas(p_esquema name) returns text language sql stable as $$
  select count(*)::text || ' tablas' from pg_stat_user_tables where schemaname = $1 and n_dead_tup >= 0
$$;

create or replace function dba.restricciones(p_tabla text) returns text language sql stable as $$
  select string_agg(conname || '(' || contype::text || ')', ' ' order by conname) from pg_constraint where conrelid = $1::regclass
$$;

create or replace function dba.columnas(p_tabla text) returns text language sql stable as $$
  select string_agg(column_name || ' ' || data_type, ', ' order by ordinal_position) from information_schema.columns where table_schema || '.' || table_name = $1
$$;

create or replace function dba.modo_bloqueo() returns text language plpgsql as $$
begin
  set local lock_timeout = '2s';
  set local work_mem = '32MB';
  set local jit = off;
  return current_setting('lock_timeout') || '/' || current_setting('work_mem') || '/' || current_setting('jit');
end $$;
