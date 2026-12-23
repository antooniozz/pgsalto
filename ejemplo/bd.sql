-- Tienda de ejemplo para PostgreSQL 14, con problemas a propósito.
create extension adminpack;
create schema tienda;
set search_path = tienda, public;

set password_encryption = 'md5';
create role vendedor login password 'solo-para-el-ejemplo';
reset password_encryption;

create table clientes (id bigint primary key, nombre text not null, creado timestamptz default now());
create table pedidos (
  id bigint primary key,
  cliente_id bigint not null references clientes on delete restrict,
  importe numeric(10, 2) not null,
  estado text not null default 'nuevo'
);
create table auditoria (id bigint generated always as identity, quien text, que text, cuando timestamptz default now());

-- 18: una tabla particionada no puede ser UNLOGGED
create unlogged table sesiones (id bigint, dia date) partition by range (dia);

-- 18: RESTRICT devuelve otro código de error y este EXCEPTION deja de capturarlo
create function borrar_cliente(p_id bigint) returns text language plpgsql as $$
begin
  delete from tienda.clientes where id = p_id;
  return 'borrado';
exception
  when foreign_key_violation then
    return 'tiene pedidos';
end $$;

-- Esta ya está preparada para la 18: no debe salir en el informe
create function borrar_cliente_bien(p_id bigint) returns text language plpgsql as $$
begin
  delete from tienda.clientes where id = p_id;
  return 'borrado';
exception
  when foreign_key_violation or restrict_violation then
    return 'tiene pedidos';
end $$;

-- 15: la función cambia de nombre
create function copia_seguridad() returns void language plpgsql as $$
begin
  perform pg_start_backup('noche', true);
end $$;

-- 15: un número pegado a una palabra
create function pedidos_grandes() returns bigint language plpgsql as $$
declare n bigint;
begin
  -- pg_stop_backup solo se nombra en este comentario: no debe salir
  select count(*) into n from tienda.pedidos where importe > 100and estado = 'nuevo';
  return n;
end $$;

-- 16: el cursor deja de llamarse como su variable
create function abrir_pedidos() returns refcursor language plpgsql as $$
declare cur_pedidos cursor for select * from tienda.pedidos;
begin
  open cur_pedidos;
  return cur_pedidos;
end $$;

-- 17: el índice usa una función que depende del search_path
create function limpiar(t text) returns text language sql immutable as $$ select lower(trim(t)) $$;
create function clave_busqueda(t text) returns text language plpgsql immutable as $$
begin
  return limpiar(t);
end $$;
create index clientes_busqueda on clientes (clave_busqueda(nombre));

-- 17: columnas que desaparecen
create view salud as select checkpoints_timed, buffers_backend from pg_stat_bgwriter;

-- 18: el trigger puede ejecutarse en el COMMIT con otro rol
create function auditar() returns trigger language plpgsql as $$
begin
  insert into tienda.auditoria (quien, que) values (current_user, tg_op);
  return null;
end $$;
create constraint trigger auditar_pedido after insert on pedidos
  deferrable initially deferred for each row execute function auditar();
