-- SpotFPV · "Pilotos cerca"
-- Pega TODO este archivo en Supabase → SQL Editor → New query → Run.
-- Se puede ejecutar más de una vez sin romper nada.

-- 1) Avisos de "voy a volar por aquí"
create table if not exists public.checkins (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  nick       text not null check (char_length(nick) between 2 and 30),
  drone      text check (char_length(drone) <= 60),
  use        text check (char_length(use) <= 20),
  msg        text check (char_length(msg) <= 140),
  area       text check (char_length(area) <= 80),
  lat        double precision not null,
  lon        double precision not null,
  starts_at  timestamptz not null default now(),
  ends_at    timestamptz not null,
  created_at timestamptz not null default now()
);
create index if not exists checkins_geo on public.checkins (lat, lon);
create index if not exists checkins_end on public.checkins (ends_at);

-- 2) Solicitudes de contacto (nadie ve el contacto del otro hasta que se acepta)
create table if not exists public.contact_requests (
  id           uuid primary key default gen_random_uuid(),
  checkin_id   uuid not null references public.checkins(id) on delete cascade,
  from_user    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  to_user      uuid not null references auth.users(id) on delete cascade,
  from_nick    text not null check (char_length(from_nick) between 2 and 30),
  msg          text check (char_length(msg) <= 200),
  from_contact text check (char_length(from_contact) <= 60),
  to_contact   text check (char_length(to_contact) <= 60),
  status       text not null default 'pending' check (status in ('pending','accepted','rejected')),
  created_at   timestamptz not null default now(),
  unique (checkin_id, from_user)
);

-- 3) Denuncias
create table if not exists public.reports (
  id          uuid primary key default gen_random_uuid(),
  reporter    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  target_user uuid not null references auth.users(id) on delete cascade,
  reason      text check (char_length(reason) <= 300),
  created_at  timestamptz not null default now()
);

-- Reglas del servidor: zona aproximada (~2 km), máximo 12 h, límites anti-spam
create or replace function public.checkin_rules() returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.user_id := auth.uid();
  new.lat := round((new.lat / 0.02)::numeric) * 0.02;
  new.lon := round((new.lon / 0.02)::numeric) * 0.02;
  if new.starts_at < now() - interval '1 hour' then new.starts_at := now(); end if;
  if new.starts_at > now() + interval '7 days' then raise exception 'Como mucho, con 7 días de antelación'; end if;
  if new.ends_at <= new.starts_at then new.ends_at := new.starts_at + interval '2 hours'; end if;
  if new.ends_at > new.starts_at + interval '12 hours' then new.ends_at := new.starts_at + interval '12 hours'; end if;
  if tg_op = 'INSERT' and (select count(*) from checkins where user_id = auth.uid() and created_at > now() - interval '1 day') >= 5 then
    raise exception 'Máximo 5 avisos al día';
  end if;
  return new;
end $$;
drop trigger if exists checkin_rules on public.checkins;
create trigger checkin_rules before insert or update on public.checkins for each row execute function public.checkin_rules();

create or replace function public.request_rules() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.from_user := auth.uid();
    new.status := 'pending';
    new.to_contact := null;
    select user_id into new.to_user from checkins where id = new.checkin_id and ends_at > now();
    if new.to_user is null then raise exception 'Ese aviso ya no está activo'; end if;
    if new.to_user = auth.uid() then raise exception 'No puedes escribirte a ti mismo'; end if;
    if (select count(*) from contact_requests where from_user = auth.uid() and created_at > now() - interval '1 day') >= 15 then
      raise exception 'Máximo 15 solicitudes al día';
    end if;
  else
    -- Solo quien recibe la solicitud puede contestarla, y solo cambia estado y su contacto
    if auth.uid() <> old.to_user then raise exception 'No permitido'; end if;
    new.from_user := old.from_user; new.to_user := old.to_user; new.checkin_id := old.checkin_id;
    new.from_nick := old.from_nick; new.msg := old.msg; new.from_contact := old.from_contact;
    if new.status <> 'accepted' then new.to_contact := null; end if;
  end if;
  return new;
end $$;
drop trigger if exists request_rules on public.contact_requests;
create trigger request_rules before insert or update on public.contact_requests for each row execute function public.request_rules();

-- Seguridad por filas: cada uno solo ve y toca lo suyo
alter table public.checkins enable row level security;
alter table public.contact_requests enable row level security;
alter table public.reports enable row level security;

drop policy if exists "ver avisos activos" on public.checkins;
create policy "ver avisos activos" on public.checkins for select to authenticated using (ends_at > now() or user_id = auth.uid());
drop policy if exists "crear mis avisos" on public.checkins;
create policy "crear mis avisos" on public.checkins for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "editar mis avisos" on public.checkins;
create policy "editar mis avisos" on public.checkins for update to authenticated using (user_id = auth.uid());
drop policy if exists "borrar mis avisos" on public.checkins;
create policy "borrar mis avisos" on public.checkins for delete to authenticated using (user_id = auth.uid());

drop policy if exists "ver mis solicitudes" on public.contact_requests;
create policy "ver mis solicitudes" on public.contact_requests for select to authenticated using (auth.uid() in (from_user, to_user));
drop policy if exists "enviar solicitud" on public.contact_requests;
create policy "enviar solicitud" on public.contact_requests for insert to authenticated with check (from_user = auth.uid());
drop policy if exists "contestar solicitud" on public.contact_requests;
create policy "contestar solicitud" on public.contact_requests for update to authenticated using (to_user = auth.uid());
drop policy if exists "borrar mis solicitudes" on public.contact_requests;
create policy "borrar mis solicitudes" on public.contact_requests for delete to authenticated using (auth.uid() in (from_user, to_user));

drop policy if exists "denunciar" on public.reports;
create policy "denunciar" on public.reports for insert to authenticated with check (reporter = auth.uid());

-- Limpieza: borra avisos caducados hace más de 2 días (se llama desde la app)
create or replace function public.cleanup_old() returns void language sql security definer set search_path = public as $$
  delete from checkins where ends_at < now() - interval '2 days';
$$;
grant execute on function public.cleanup_old() to authenticated;
