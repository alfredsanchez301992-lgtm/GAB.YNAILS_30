-- =====================================================================
--  TaResuelto · ACTUALIZACIÓN 2: registro de profesionales y avisos
--  Cómo usarlo: Supabase › SQL Editor › New query › pega TODO esto › Run
--  (Se puede correr más de una vez sin dañar nada.)
--  Requisito: haber corrido antes base-de-datos.sql
-- =====================================================================

-- 1) PERFILES: datos de las profesionales
do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'perfiles' and column_name = 'aprobado') then
    alter table public.perfiles add column aprobado boolean not null default false;
    -- Las profesionales que ya existían (Gaby) quedan aprobadas
    update public.perfiles set aprobado = true where rol = 'profesional';
  end if;
end $$;

alter table public.perfiles
  add column if not exists whatsapp  text,
  add column if not exists instagram text,
  add column if not exists zona      text,
  add column if not exists servicios text[] not null default '{}';

-- 2) RESERVAS: a qué profesional va cada cita
alter table public.reservas
  add column if not exists profesional_id uuid references public.perfiles (id) on delete set null,
  add column if not exists notificada_en  timestamptz,
  add column if not exists editada_en     timestamptz;   -- última vez que la profesional cambió la cita

-- Enlace privado del calendario de cada profesional (para el calendario del teléfono)
alter table public.perfiles
  add column if not exists calendario_token uuid not null default gen_random_uuid();
create index if not exists reservas_profesional_idx on public.reservas (profesional_id);

-- Las citas viejas se le asignan a la primera profesional (Gaby)
update public.reservas
set profesional_id = (select id from public.perfiles where rol = 'profesional' and aprobado order by creado_en limit 1)
where profesional_id is null;

-- 3) Crear el perfil al registrarse (cliente o profesional)
create or replace function public.crear_perfil()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  es_pro boolean := (m ->> 'tipo') = 'profesional';
begin
  insert into public.perfiles (id, nombre, telefono, correo, rol, aprobado, whatsapp, instagram, zona, servicios)
  values (
    new.id,
    coalesce(m ->> 'nombre', split_part(new.email, '@', 1)),
    m ->> 'telefono',
    new.email,
    case when lower(new.email) = 'alfredsanchez301992@gmail.com' then 'admin'   -- administrador de TaResuelto
         when es_pro then 'profesional' else 'cliente' end,
    lower(new.email) = 'alfredsanchez301992@gmail.com',                                   -- toda profesional nueva empieza SIN aprobar (solo el admin queda aprobado)
    case when es_pro then coalesce(m ->> 'whatsapp', m ->> 'telefono') end,
    case when es_pro then m ->> 'instagram' end,
    case when es_pro then m ->> 'zona' end,
    case when es_pro and jsonb_typeof(m -> 'servicios') = 'array'
         then array(select jsonb_array_elements_text(m -> 'servicios')) else '{}' end
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

-- 4) Funciones de ayuda
create or replace function public.mi_aprobado()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select aprobado from public.perfiles where id = auth.uid()), false);
$$;

create or replace function public.es_profesional_aprobada(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.perfiles where id = p and rol = 'profesional' and aprobado);
$$;

-- Lista pública de profesionales aprobadas (sin teléfono ni correo)
create or replace function public.profesionales_publicos()
returns table (id uuid, nombre text, foto_url text, instagram text, zona text, servicios text[])
language sql stable security definer set search_path = public as $$
  select id, nombre, foto_url, instagram, zona, servicios
  from public.perfiles
  where rol = 'profesional' and aprobado
  order by creado_en;
$$;
grant execute on function public.profesionales_publicos() to anon, authenticated;

-- 5) SEGURIDAD (reemplaza las reglas anteriores)
--    · Cada cliente ve solo sus citas.
--    · Cada profesional ve solo SUS citas y los clientes que le reservaron.
--    · Solo la profesional de la cita puede aceptarla, desde su panel.
drop policy if exists "ver perfiles" on public.perfiles;
create policy "ver perfiles" on public.perfiles for select to authenticated
  using (
    id = auth.uid()
    or exists (select 1 from public.reservas r where r.cliente_id = perfiles.id and r.profesional_id = auth.uid())
  );

drop policy if exists "editar mi perfil" on public.perfiles;
create policy "editar mi perfil" on public.perfiles for update to authenticated
  using (id = auth.uid())
  with check (id = auth.uid() and rol = public.mi_rol() and aprobado = public.mi_aprobado());  -- nadie se aprueba solo

drop policy if exists "ver reservas" on public.reservas;
create policy "ver reservas" on public.reservas for select to authenticated
  using (cliente_id = auth.uid() or profesional_id = auth.uid());

drop policy if exists "crear reserva" on public.reservas;
create policy "crear reserva" on public.reservas for insert to authenticated
  with check (cliente_id = auth.uid() and estado = 'pendiente' and notificada_en is null
              and editada_en is null and public.es_profesional_aprobada(profesional_id));

drop policy if exists "profesional gestiona" on public.reservas;
create policy "profesional gestiona" on public.reservas for update to authenticated
  using (profesional_id = auth.uid())
  with check (profesional_id = auth.uid());

-- 6) Candado extra: qué cambios se permiten en una cita
--    · El cliente solo puede cancelar.
--    · La profesional puede editar la cita completa (fecha, hora, servicios,
--      dirección, nota) mientras esté pendiente o confirmada, y cambiar el estado.
create or replace function public.proteger_reserva()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  cambio_datos boolean;
begin
  if auth.uid() is null then return new; end if;   -- cambios del sistema (avisos)
  if new.cliente_id is distinct from old.cliente_id or new.profesional_id is distinct from old.profesional_id
     or new.codigo is distinct from old.codigo or new.notificada_en is distinct from old.notificada_en
     or new.creado_en is distinct from old.creado_en then
    raise exception 'Ese dato de la cita no se puede cambiar';
  end if;

  cambio_datos := new.personas is distinct from old.personas
     or new.fecha is distinct from old.fecha or new.hora is distinct from old.hora
     or new.direccion is distinct from old.direccion or new.edificio is distinct from old.edificio
     or new.apartamento is distinct from old.apartamento or new.nota is distinct from old.nota;

  if cambio_datos then
    if auth.uid() is distinct from old.profesional_id then
      raise exception 'Solo la profesional puede editar la cita';
    end if;
    if old.estado not in ('pendiente', 'confirmada') then
      raise exception 'Esta cita ya no se puede editar';
    end if;
    if jsonb_typeof(new.personas) <> 'array' or jsonb_array_length(new.personas) = 0
       or trim(coalesce(new.direccion, '')) = '' or trim(coalesce(new.hora, '')) = '' then
      raise exception 'Faltan datos de la cita';
    end if;
    new.editada_en := now();
  else
    new.editada_en := old.editada_en;   -- nadie lo cambia a mano
  end if;
  if new.estado is distinct from old.estado then
    if auth.uid() = old.profesional_id then
      if not ((old.estado = 'pendiente'  and new.estado in ('confirmada', 'rechazada'))
           or (old.estado = 'confirmada' and new.estado in ('completada', 'cancelada'))) then
        raise exception 'Cambio de estado no permitido';
      end if;
    elsif auth.uid() = old.cliente_id then
      if not (old.estado in ('pendiente', 'confirmada') and new.estado = 'cancelada') then
        raise exception 'Solo puedes cancelar tu cita';
      end if;
    else
      raise exception 'Sin permiso';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists antes_de_cambiar_reserva on public.reservas;
create trigger antes_de_cambiar_reserva
  before update on public.reservas
  for each row execute function public.proteger_reserva();

-- 7) Panel en vivo: la cita nueva aparece sola en el panel de la profesional
do $$
begin
  alter publication supabase_realtime add table public.reservas;
exception when duplicate_object then null;
end $$;

-- 8) AVISO AUTOMÁTICO: al crearse una cita se llama a la función "notificar-cita"
--    (que manda el WhatsApp y el correo a la profesional)
create extension if not exists pg_net;

create or replace function public.avisar_cita_nueva()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url     := 'https://pxklelabsqxrmlkjplxe.supabase.co/functions/v1/notificar-cita',
    body    := jsonb_build_object('record', jsonb_build_object('id', new.id)),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
  return new;
exception when others then
  return new;   -- si el aviso falla, la cita se guarda igual
end;
$$;

drop trigger if exists al_crear_reserva on public.reservas;
create trigger al_crear_reserva
  after insert on public.reservas
  for each row execute function public.avisar_cita_nueva();


-- =====================================================================
--  APROBAR A UNA PROFESIONAL NUEVA
--  Opción fácil: Supabase › Table Editor › perfiles › busca su fila ›
--  cambia "aprobado" a TRUE › Save.
--  O corre esta línea con su correo:
--
--  update public.perfiles set aprobado = true where correo = 'CORREO@gmail.com' and rol = 'profesional';
-- =====================================================================


-- =====================================================================
--  9) ADMINISTRADOR DE LA PÁGINA (aprueba o rechaza profesionales)
-- =====================================================================
alter table public.perfiles drop constraint if exists perfiles_rol_check;
alter table public.perfiles add constraint perfiles_rol_check check (rol in ('cliente', 'profesional', 'admin'));

create or replace function public.es_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.mi_rol() = 'admin', false);
$$;

-- El administrador ve todos los perfiles y todas las citas
drop policy if exists "ver perfiles" on public.perfiles;
create policy "ver perfiles" on public.perfiles for select to authenticated
  using (
    id = auth.uid()
    or public.es_admin()
    or exists (select 1 from public.reservas r where r.cliente_id = perfiles.id and r.profesional_id = auth.uid())
  );

drop policy if exists "ver reservas" on public.reservas;
create policy "ver reservas" on public.reservas for select to authenticated
  using (cliente_id = auth.uid() or profesional_id = auth.uid() or public.es_admin());

-- Solo el administrador puede aprobar, pausar o rechazar profesionales
drop policy if exists "admin gestiona perfiles" on public.perfiles;
create policy "admin gestiona perfiles" on public.perfiles for update to authenticated
  using (public.es_admin())
  with check (public.es_admin());

-- Administrador de TaResuelto: alfredsanchez301992@gmail.com
-- (si la cuenta ya existe se vuelve administrador ahora; si no, al registrarse)
update public.perfiles set rol = 'admin', aprobado = true
where lower(correo) = 'alfredsanchez301992@gmail.com';

-- =====================================================================
--  OTRO ADMINISTRADOR (si algún día hace falta):
--  1) Que se registre en la página como cliente.
--  2) Corre esta línea con su correo:
--
--  update public.perfiles set rol = 'admin', aprobado = true where correo = 'TU_CORREO@gmail.com';
--
--  Después entra a la página › Iniciar sesión › te lleva al panel de administrador (?p=admin).
-- =====================================================================

-- 10) Cerrar funciones internas (recomendación de seguridad de Supabase)
revoke execute on function public.avisar_cita_nueva() from public, anon, authenticated;
revoke execute on function public.crear_perfil() from public, anon, authenticated;
revoke execute on function public.proteger_reserva() from public, anon, authenticated;
revoke execute on function public.es_admin() from public, anon;
revoke execute on function public.es_profesional() from public, anon;
revoke execute on function public.es_profesional_aprobada(uuid) from public, anon;
revoke execute on function public.mi_aprobado() from public, anon;
revoke execute on function public.mi_rol() from public, anon;
grant execute on function public.es_admin(), public.es_profesional(), public.es_profesional_aprobada(uuid), public.mi_aprobado(), public.mi_rol() to authenticated;

-- 11) El cliente ve el WhatsApp de la profesional solo si tiene una cita con ella
create or replace function public.whatsapp_profesional(p uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(nullif(pr.whatsapp, ''), pr.telefono)
  from public.perfiles pr
  where pr.id = p and pr.rol = 'profesional'
    and exists (select 1 from public.reservas r where r.profesional_id = p and r.cliente_id = auth.uid());
$$;
revoke execute on function public.whatsapp_profesional(uuid) from public, anon;
grant execute on function public.whatsapp_profesional(uuid) to authenticated;

-- 12) Solo los clientes pueden reservar (ni profesionales ni administrador)
drop policy if exists "crear reserva" on public.reservas;
create policy "crear reserva" on public.reservas for insert to authenticated
  with check (cliente_id = auth.uid() and public.mi_rol() = 'cliente' and estado = 'pendiente'
              and notificada_en is null and editada_en is null
              and public.es_profesional_aprobada(profesional_id));

-- 13) Reservar con al menos 2 horas de anticipación (hora de República Dominicana)
create or replace function public.momento_cita(f date, h text)
returns timestamptz language sql stable set search_path = public as $$
  select (f + (to_timestamp(trim(h), 'HH12:MI AM') at time zone current_setting('TimeZone'))::time)
         at time zone 'America/Santo_Domingo';
$$;
drop policy if exists "crear reserva" on public.reservas;
create policy "crear reserva" on public.reservas for insert to authenticated
  with check (cliente_id = auth.uid() and public.mi_rol() = 'cliente' and estado = 'pendiente'
              and notificada_en is null and editada_en is null
              and public.es_profesional_aprobada(profesional_id)
              and public.momento_cita(fecha, hora) >= now() + interval '110 minutes');

-- 14) Sin registro abierto de profesionales: toda cuenta nueva es de cliente.
--     El administrador convierte a un cliente en profesional desde su panel (pestaña Clientes).
create or replace function public.crear_perfil()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  es_admin boolean := lower(new.email) = 'alfredsanchez301992@gmail.com';
begin
  insert into public.perfiles (id, nombre, telefono, correo, rol, aprobado)
  values (new.id, coalesce(m ->> 'nombre', split_part(new.email, '@', 1)), m ->> 'telefono', new.email,
          case when es_admin then 'admin' else 'cliente' end, es_admin)
  on conflict (id) do nothing;
  return new;
end;
$$;
revoke execute on function public.crear_perfil() from public, anon, authenticated;
