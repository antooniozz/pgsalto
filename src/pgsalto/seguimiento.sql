create schema if not exists pgsalto;

create table if not exists pgsalto.proyectos (
  id bigint generated always as identity primary key,
  nombre text not null unique
);

create table if not exists pgsalto.analisis (
  id bigint generated always as identity primary key,
  proyecto_id bigint not null references pgsalto.proyectos on delete cascade,
  hecho_el timestamptz not null default now(),
  de int not null,
  a int not null,
  origenes text[] not null,
  total int not null
);

create table if not exists pgsalto.hallazgos (
  proyecto_id bigint not null references pgsalto.proyectos on delete cascade,
  huella text not null,
  regla text not null,
  version int not null,
  gravedad text not null,
  origen text not null check (origen in ('bd', 'codigo')),
  lugar text not null,
  linea int,
  fragmento text not null,
  estado text not null default 'pendiente'
    check (estado in ('pendiente', 'corregido', 'ignorado', 'falso_positivo')),
  nota text not null default '',
  visto_primero timestamptz not null default now(),
  visto_ultimo timestamptz not null default now(),
  primary key (proyecto_id, huella)
);

create index if not exists hallazgos_estado on pgsalto.hallazgos (proyecto_id, estado);
