-- ARQUIVO SOMBRIO — configuração do banco (cole tudo no SQL Editor do Supabase e clique em Run)
-- Pode rodar de novo sem problema: ele só cria o que ainda não existe e atualiza as funções.

-- Quem comprou (o e-mail da compra)
create table if not exists public.assinantes (
  email text primary key,
  ativo boolean not null default true,
  obs text,
  criado_em timestamptz not null default now()
);

-- Aparelhos de cada conta (limite: 2)
create table if not exists public.aparelhos (
  user_id uuid not null references auth.users on delete cascade,
  device_id text not null,
  descricao text,
  criado_em timestamptz not null default now(),
  ultimo_acesso timestamptz not null default now(),
  primary key (user_id, device_id)
);

-- Tentativas de entrar num 3º aparelho
create table if not exists public.bloqueios (
  id bigserial primary key,
  user_id uuid references auth.users on delete cascade,
  email text,
  device_id text,
  descricao text,
  criado_em timestamptz not null default now(),
  resolvido boolean not null default false
);

-- Links dos vídeos (só quem tem assinatura recebe)
create table if not exists public.videos (
  episodio text primary key,
  link text not null
);

-- Administradores (você)
create table if not exists public.admins (
  user_id uuid primary key references auth.users on delete cascade
);

-- Ninguém lê essas tabelas direto: tudo passa pelas funções abaixo
alter table public.assinantes enable row level security;
alter table public.aparelhos  enable row level security;
alter table public.bloqueios  enable row level security;
alter table public.videos     enable row level security;
alter table public.admins     enable row level security;

-- Quais episódios já têm vídeo (sem o link) — aberto para todos, para o site mostrar "Assinantes"
create or replace function public.disponiveis()
returns text[] language sql security definer set search_path = public stable as $$
  select coalesce(array_agg(episodio), '{}') from videos;
$$;

-- Entrar: confere assinatura e limite de aparelhos; se estiver tudo certo, devolve os links
create or replace function public.acessar(p_device text, p_desc text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  mail text := lower(auth.jwt() ->> 'email');
  n int;
begin
  if uid is null then return jsonb_build_object('ok', false, 'motivo', 'login'); end if;
  if p_device is null or length(p_device) < 8 then return jsonb_build_object('ok', false, 'motivo', 'aparelho'); end if;
  if not exists (select 1 from assinantes where lower(email) = mail and ativo) then
    return jsonb_build_object('ok', false, 'motivo', 'sem_assinatura');
  end if;
  if exists (select 1 from aparelhos where user_id = uid and device_id = p_device) then
    update aparelhos set ultimo_acesso = now(), descricao = left(p_desc, 200)
      where user_id = uid and device_id = p_device;
  else
    select count(*) into n from aparelhos where user_id = uid;
    if n >= 2 then
      if not exists (select 1 from bloqueios where user_id = uid and device_id = p_device and not resolvido) then
        insert into bloqueios (user_id, email, device_id, descricao) values (uid, mail, p_device, left(p_desc, 200));
      end if;
      return jsonb_build_object('ok', false, 'motivo', 'limite');
    end if;
    insert into aparelhos (user_id, device_id, descricao) values (uid, p_device, left(p_desc, 200));
  end if;
  return jsonb_build_object('ok', true,
    'videos', (select coalesce(jsonb_object_agg(episodio, link), '{}'::jsonb) from videos));
end $$;

-- ===== Funções do painel do administrador =====
create or replace function public.eh_admin()
returns boolean language sql security definer set search_path = public stable as $$
  select exists (select 1 from admins where user_id = auth.uid());
$$;

create or replace function public.admin_painel()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not eh_admin() then raise exception 'sem permissão'; end if;
  return jsonb_build_object(
    'assinantes', (select coalesce(jsonb_agg(x order by x.criado_em desc), '[]'::jsonb) from (
        select a.email, a.ativo, a.obs, a.criado_em,
               (u.id is not null) as tem_conta,
               (select count(*) from aparelhos p where p.user_id = u.id) as aparelhos
        from assinantes a left join auth.users u on lower(u.email) = lower(a.email)) x),
    'bloqueios', (select coalesce(jsonb_agg(b order by b.criado_em desc), '[]'::jsonb) from (
        select id, email, descricao, criado_em from bloqueios where not resolvido) b),
    'videos', (select coalesce(jsonb_object_agg(episodio, link), '{}'::jsonb) from videos),
    'eventos', (select coalesce(jsonb_agg(e order by e.recebido_em desc), '[]'::jsonb) from (
        select recebido_em, evento, email, acao from eventos_kiwify order by recebido_em desc limit 15) e));
end $$;

create or replace function public.admin_assinante(p_email text, p_ativo boolean, p_obs text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not eh_admin() then raise exception 'sem permissão'; end if;
  insert into assinantes (email, ativo, obs) values (lower(trim(p_email)), p_ativo, p_obs)
  on conflict (email) do update set ativo = excluded.ativo, obs = coalesce(excluded.obs, assinantes.obs);
end $$;

create or replace function public.admin_remover(p_email text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not eh_admin() then raise exception 'sem permissão'; end if;
  delete from assinantes where lower(email) = lower(trim(p_email));
end $$;

-- Libera os aparelhos de uma conta (zera a contagem) e marca os bloqueios como resolvidos
create or replace function public.admin_liberar(p_email text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not eh_admin() then raise exception 'sem permissão'; end if;
  delete from aparelhos where user_id in (select id from auth.users where lower(email) = lower(trim(p_email)));
  update bloqueios set resolvido = true where lower(email) = lower(trim(p_email));
end $$;

-- Salva o link de um episódio (link vazio = remove o vídeo)
create or replace function public.admin_video(p_episodio text, p_link text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not eh_admin() then raise exception 'sem permissão'; end if;
  if coalesce(trim(p_link), '') = '' then
    delete from videos where episodio = p_episodio;
  else
    insert into videos (episodio, link) values (p_episodio, trim(p_link))
    on conflict (episodio) do update set link = excluded.link;
  end if;
end $$;

-- Quem pode chamar o quê
revoke all on function public.disponiveis() from public, anon, authenticated;
revoke all on function public.acessar(text, text) from public, anon, authenticated;
revoke all on function public.eh_admin() from public, anon, authenticated;
revoke all on function public.admin_painel() from public, anon, authenticated;
revoke all on function public.admin_assinante(text, boolean, text) from public, anon, authenticated;
revoke all on function public.admin_remover(text) from public, anon, authenticated;
revoke all on function public.admin_liberar(text) from public, anon, authenticated;
revoke all on function public.admin_video(text, text) from public, anon, authenticated;
grant execute on function public.disponiveis() to anon, authenticated;
grant execute on function public.acessar(text, text) to authenticated;
grant execute on function public.eh_admin() to authenticated;
grant execute on function public.admin_painel() to authenticated;
grant execute on function public.admin_assinante(text, boolean, text) to authenticated;
grant execute on function public.admin_remover(text) to authenticated;
grant execute on function public.admin_liberar(text) to authenticated;
grant execute on function public.admin_video(text, text) to authenticated;

-- ===== Kiwify: registro dos avisos de compra (para conferir se está chegando) =====
create table if not exists public.eventos_kiwify (
  id bigserial primary key,
  recebido_em timestamptz not null default now(),
  evento text,
  email text,
  acao text,
  dados jsonb
);
alter table public.eventos_kiwify enable row level security;
