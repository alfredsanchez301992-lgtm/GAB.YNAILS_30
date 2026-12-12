-- =====================================================================
--  TaResuelto · Base de datos (Supabase)
--  Cómo usarlo: Supabase › SQL Editor › New query › pega TODO esto › Run
-- =====================================================================

-- 1) PERFILES: un registro por cada cliente (y por Gaby)
create table if not exists public.perfiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  nombre     text not null,
  telefono   text,
  correo     text,
  foto_url   text,
  rol        text not null default 'cliente' check (rol in ('cliente', 'profesional')),
  creado_en  timestamptz not null default now()
);

-- 2) RESERVAS
create table if not exists public.reservas (
  id           bigint generated always as identity primary key,
  codigo       text not null default upper(substr(md5(random()::text), 1, 6)),
  cliente_id   uuid not null default auth.uid() references public.perfiles (id) on delete cascade,
  personas     jsonb not null,            -- [{ "nombre": "...", "servicios": ["...", "..."] }]
  fecha        date not null,
  hora         text not null,
  direccion    text not null,
  edificio     text,
  apartamento  text,
  nota         text,
  estado       text not null default 'pendiente'
               check (estado in ('pendiente', 'confirmada', 'completada', 'rechazada', 'cancelada')),
  creado_en    timestamptz not null default now()
);
create index if not exists reservas_cliente_idx on public.reservas (cliente_id);
create index if not exists reservas_fecha_idx on public.reservas (fecha);

-- 3) Crear el perfil automáticamente cuando alguien se registra
create or replace function public.crear_perfil()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.perfiles (id, nombre, telefono, correo)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'nombre', split_part(new.email, '@', 1)),
    new.raw_user_meta_data ->> 'telefono',
    new.email
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists al_registrarse on auth.users;
create trigger al_registrarse
  after insert on auth.users
  for each row execute function public.crear_perfil();

-- 4) Funciones de ayuda para los permisos
create or replace function public.mi_rol()
returns text language sql stable security definer set search_path = public as $$
  select rol from public.perfiles where id = auth.uid();
$$;

create or replace function public.es_profesional()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.mi_rol() = 'profesional', false);
$$;

-- 5) SEGURIDAD: cada cliente ve solo lo suyo; Gaby (profesional) ve todo
alter table public.perfiles enable row level security;
alter table public.reservas enable row level security;

drop policy if exists "ver perfiles" on public.perfiles;
create policy "ver perfiles" on public.perfiles for select to authenticated
  using (id = auth.uid() or public.es_profesional());

drop policy if exists "editar mi perfil" on public.perfiles;
create policy "editar mi perfil" on public.perfiles for update to authenticated
  using (id = auth.uid())
  with check (id = auth.uid() and rol = public.mi_rol());   -- nadie puede darse el rol de profesional

drop policy if exists "ver reservas" on public.reservas;
create policy "ver reservas" on public.reservas for select to authenticated
  using (cliente_id = auth.uid() or public.es_profesional());

drop policy if exists "crear reserva" on public.reservas;
create policy "crear reserva" on public.reservas for insert to authenticated
  with check (cliente_id = auth.uid() and estado = 'pendiente');

drop policy if exists "cliente cancela" on public.reservas;
create policy "cliente cancela" on public.reservas for update to authenticated
  using (cliente_id = auth.uid() and estado in ('pendiente', 'confirmada'))
  with check (cliente_id = auth.uid() and estado = 'cancelada');

drop policy if exists "profesional gestiona" on public.reservas;
create policy "profesional gestiona" on public.reservas for update to authenticated
  using (public.es_profesional())
  with check (public.es_profesional());

-- 6) FOTOS DE PERFIL (Storage)
insert into storage.buckets (id, name, public)
values ('fotos', 'fotos', true)
on conflict (id) do nothing;

drop policy if exists "subir mi foto" on storage.objects;
create policy "subir mi foto" on storage.objects for insert to authenticated
  with check (bucket_id = 'fotos' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "cambiar mi foto" on storage.objects;
create policy "cambiar mi foto" on storage.objects for update to authenticated
  using (bucket_id = 'fotos' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists "ver fotos" on storage.objects;
create policy "ver fotos" on storage.objects for select
  using (bucket_id = 'fotos');


-- =====================================================================
--  DESPUÉS de que Gaby se registre en la página, corre SOLO esta línea
--  (cambia el correo por el de ella) para darle acceso al panel:
--
--  update public.perfiles set rol = 'profesional' where correo = 'CORREO_DE_GABY@gmail.com';
-- =====================================================================
