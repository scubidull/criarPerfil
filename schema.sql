-- Meu Cantinho: esquema do banco (Supabase).
-- Cole tudo no SQL Editor do Supabase e clique em Run.

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text unique not null check (username ~ '^[a-z0-9_]{3,30}$'),
  display_name text not null default '',
  bio text not null default '' check (char_length(bio) <= 500),
  location text not null default '' check (char_length(location) <= 60),
  status_emoji text not null default '🙂',
  status_text text not null default '' check (char_length(status_text) <= 60),
  avatar_url text,
  banner_url text,
  banner_type text not null default 'image' check (banner_type in ('image','gif','video')),
  theme jsonb not null default '{}'::jsonb,
  invite_code text unique not null,
  created_at timestamptz not null default now()
);

-- Quem já digitou o código de quem
create table public.unlocked (
  viewer uuid not null references auth.users(id) on delete cascade,
  profile uuid not null references public.profiles(id) on delete cascade,
  primary key (viewer, profile)
);

create table public.follows (
  follower uuid not null references public.profiles(id) on delete cascade,
  following uuid not null references public.profiles(id) on delete cascade,
  primary key (follower, following),
  check (follower <> following)
);

create table public.messages (
  id bigint generated always as identity primary key,
  sender uuid not null references public.profiles(id) on delete cascade,
  receiver uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(body) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index on public.messages (receiver, created_at);
create index on public.messages (sender, created_at);

-- Código de convite (8 caracteres, sem letras confusas)
create or replace function public.gen_code() returns text language sql as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', (floor(random()*32)+1)::int, 1), '')
  from generate_series(1,8);
$$;

-- Cria o perfil automaticamente quando a conta é criada
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare u text := lower(coalesce(new.raw_user_meta_data->>'username', 'user' || substr(new.id::text, 1, 6)));
begin
  if exists (select 1 from profiles where username = u) then
    u := u || (floor(random()*9000 + 1000)::int)::text;
  end if;
  insert into profiles (id, username, display_name, invite_code) values (new.id, u, u, gen_code());
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Digitar um código desbloqueia o perfil
create or replace function public.unlock_profile(code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  select id into pid from profiles where invite_code = upper(trim(code));
  if pid is null then raise exception 'codigo_invalido'; end if;
  if pid <> auth.uid() then
    insert into unlocked (viewer, profile) values (auth.uid(), pid) on conflict do nothing;
  end if;
  return pid;
end $$;

-- Contagem pública de seguidores e seguindo
create or replace function public.follow_counts(pid uuid)
returns table (followers bigint, following bigint)
language sql security definer set search_path = public as $$
  select (select count(*) from follows where following = pid),
         (select count(*) from follows where follower = pid);
$$;

-- Segurança por linha
alter table public.profiles enable row level security;
alter table public.unlocked enable row level security;
alter table public.follows enable row level security;
alter table public.messages enable row level security;

-- Você vê: o seu perfil, quem desbloqueou, seus seguidores e quem te escreveu
create policy "ver perfis" on public.profiles for select to authenticated using (
  id = auth.uid()
  or exists (select 1 from unlocked u where u.viewer = auth.uid() and u.profile = profiles.id)
  or exists (select 1 from follows f where f.following = auth.uid() and f.follower = profiles.id)
  or exists (select 1 from messages m where m.sender = profiles.id and m.receiver = auth.uid())
);
create policy "editar o proprio perfil" on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

create policy "ver desbloqueios" on public.unlocked for select to authenticated using (viewer = auth.uid());

create policy "ver follows" on public.follows for select to authenticated
  using (follower = auth.uid() or following = auth.uid());
create policy "seguir quem desbloqueou" on public.follows for insert to authenticated with check (
  follower = auth.uid()
  and exists (select 1 from unlocked u where u.viewer = auth.uid() and u.profile = following)
);
create policy "deixar de seguir" on public.follows for delete to authenticated using (follower = auth.uid());

create policy "ver minhas mensagens" on public.messages for select to authenticated
  using (sender = auth.uid() or receiver = auth.uid());
create policy "enviar mensagem" on public.messages for insert to authenticated with check (
  sender = auth.uid()
  and (
    exists (select 1 from unlocked u where u.viewer = auth.uid() and u.profile = receiver)
    or exists (select 1 from unlocked u where u.viewer = receiver and u.profile = auth.uid())
  )
);

-- Chat em tempo real
alter publication supabase_realtime add table public.messages;

-- Fotos, banners, GIFs e vídeos (até 50 MB)
insert into storage.buckets (id, name, public, file_size_limit)
values ('media', 'media', true, 52428800) on conflict (id) do nothing;

create policy "media: leitura publica" on storage.objects for select using (bucket_id = 'media');
create policy "media: enviar na propria pasta" on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "media: trocar na propria pasta" on storage.objects for update to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "media: apagar na propria pasta" on storage.objects for delete to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = auth.uid()::text);
