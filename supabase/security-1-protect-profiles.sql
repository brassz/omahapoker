-- SEGURANÇA 1 de 2 — rode no SQL Editor do Supabase AGORA (não quebra o site atual).
--
-- O que corrige:
--   a) jogador logado conseguia virar admin/gerente/consultor pelo console do navegador;
--   b) visitante sem login conseguia chamar funções internas (ex.: criar gerente);
--   c) cria wallet_apply, a função que passa a movimentar o saldo nos jogos.
--
-- Depois: publique o site e então rode security-2-lock-balance.sql.
-- Pode ser rodado de novo sem desfazer o passo 2.

-- ========== a) Colunas que o navegador pode alterar em profiles ==========

-- Lista do que é PERMITIDO: coluna nova já nasce protegida.
-- Só cria se não existir, para não reabrir o saldo depois do passo 2.
do $$
begin
  if to_regprocedure('public.profiles_client_columns()') is null then
    create function public.profiles_client_columns()
    returns text[]
    language sql
    immutable
    as $f$
      select array[
        'display_name', 'phone', 'updated_at',
        'hands_played', 'hands_won', 'hands_lost', 'hands_folded',
        'player_credits'
      ]::text[];
    $f$;
  end if;
end $$;

grant execute on function public.profiles_client_columns() to authenticated, service_role;

-- SECURITY INVOKER de propósito: current_user mostra quem está gravando.
-- Navegador = authenticated/anon. Funções do servidor (admin, PIX, gerente) = dono, liberado.
create or replace function public.guard_profile_columns()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    -- Perfil criado pelo navegador nasce sempre zerado e sem cargo.
    return jsonb_populate_record(new, '{
      "player_credits": 0, "bank_credits": 0,
      "is_admin": false, "is_manager": false, "is_consultant": false,
      "referral_code": null, "referred_by": null, "managed_by": null,
      "commission_percent": 0
    }'::jsonb);
  end if;

  if (to_jsonb(new) - public.profiles_client_columns())
     is distinct from (to_jsonb(old) - public.profiles_client_columns()) then
    raise exception 'Alteração não permitida neste perfil';
  end if;

  return new;
end;
$$;

drop trigger if exists profiles_guard_columns on public.profiles;
create trigger profiles_guard_columns
  before insert or update on public.profiles
  for each row execute function public.guard_profile_columns();

-- ========== c) Movimentação de saldo ==========

create table if not exists public.wallet_ledger (
  op_id uuid primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  game text not null,
  delta numeric(14,2) not null,
  balance_after numeric(14,2) not null,
  created_at timestamptz not null default now()
);

create index if not exists wallet_ledger_user_created_idx
  on public.wallet_ledger (user_id, created_at desc);

-- Quanto o jogador já apostou no jogo e ainda não recebeu de volta.
create table if not exists public.wallet_stakes (
  user_id uuid not null references public.profiles (id) on delete cascade,
  game text not null,
  staked numeric(14,2) not null default 0,
  primary key (user_id, game)
);

alter table public.wallet_ledger enable row level security;
alter table public.wallet_stakes enable row level security;
revoke all on public.wallet_ledger from public, anon, authenticated;
revoke all on public.wallet_stakes from public, anon, authenticated;
grant select on public.wallet_ledger to authenticated;

drop policy if exists "wallet_ledger_admin_select" on public.wallet_ledger;
create policy "wallet_ledger_admin_select"
  on public.wallet_ledger for select
  to authenticated
  using (public.is_admin());

-- Maior retorno possível (aposta incluída) por crédito apostado, conforme a tabela de cada jogo.
-- Mudou o prêmio de um jogo? Atualize aqui também, senão o prêmio maior será recusado.
create or replace function public.game_max_return(p_game text)
returns numeric
language sql
immutable
as $$
  select case p_game
    when 'omaha' then 2
    when 'bacbo' then 2
    when 'ronda' then 2
    when '21' then 2.5            -- blackjack 3:2
    when 'trincacaipira' then 2.5 -- sequência
    when 'caipira' then 4         -- 3 dados
    when 'baccarat' then 9        -- empate
    when 'roleta' then 15         -- verde
    when 'bolaquente' then 16     -- exato 8x com bola de ouro
    when 'caribbean' then 34      -- royal: (1 + 2x50) / 3
    when 'ultimate' then 505      -- blind com royal
    when 'slots' then 750         -- 5 linhas de 150x
    when 'crep' then 4096         -- a aposta presa dobra a cada vitória (12 seguidas)
  end::numeric;
$$;

-- p_delta negativo = aposta; positivo = prêmio/devolução.
-- p_op_id evita lançar duas vezes quando a internet cai e o navegador repete o envio.
create or replace function public.wallet_apply(
  p_op_id uuid,
  p_game text,
  p_delta numeric
)
returns numeric
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  v_game text := lower(trim(coalesce(p_game, '')));
  v_delta numeric;
  v_max_return numeric;
  v_max_bet numeric;
  v_balance numeric;
  v_staked numeric;
  v_owner uuid;
begin
  if uid is null then
    raise exception 'Faça login para jogar';
  end if;
  -- NaN é maior que qualquer número no Postgres, então também cai aqui.
  if p_op_id is null or p_delta is null or abs(p_delta) >= 100000000 then
    raise exception 'Movimentação inválida';
  end if;

  v_delta := round(p_delta, 2);
  v_max_return := public.game_max_return(v_game);
  if v_delta = 0 or v_max_return is null then
    raise exception 'Movimentação inválida';
  end if;

  -- Trava o perfil: apostas, saques e depósitos do mesmo jogador entram em fila.
  select player_credits into v_balance
  from public.profiles where id = uid for update;
  if not found then
    raise exception 'Perfil não encontrado';
  end if;

  select user_id into v_owner from public.wallet_ledger where op_id = p_op_id;
  if found then
    if v_owner <> uid then
      raise exception 'Movimentação inválida';
    end if;
    return v_balance; -- já lançada
  end if;

  if v_delta < 0 then
    select coalesce(max_bet, 200) into v_max_bet from public.game_settings where id = 1;
    -- Maior débito único legítimo: Play 4x do Ultimate (+25 do Trips).
    if -v_delta > coalesce(v_max_bet, 200) * 4 + 25 then
      raise exception 'Aposta acima do máximo permitido';
    end if;
    if v_balance + v_delta < 0 then
      raise exception 'Saldo insuficiente';
    end if;

    insert into public.wallet_stakes as w (user_id, game, staked)
    values (uid, v_game, -v_delta)
    on conflict (user_id, game) do update set staked = w.staked + excluded.staked;
  else
    select staked into v_staked
    from public.wallet_stakes where user_id = uid and game = v_game;
    if v_delta > coalesce(v_staked, 0) * v_max_return then
      raise exception 'Prêmio não confere com a aposta';
    end if;

    -- O crep paga o ponto com a aposta principal ainda na mesa; os outros pagam uma vez por rodada.
    if v_game <> 'crep' then
      update public.wallet_stakes set staked = 0
      where user_id = uid and game = v_game;
    end if;
  end if;

  update public.profiles
  set player_credits = player_credits + v_delta
  where id = uid
  returning player_credits into v_balance;

  insert into public.wallet_ledger (op_id, user_id, game, delta, balance_after)
  values (p_op_id, uid, v_game, v_delta, v_balance);

  return v_balance;
end;
$$;

grant execute on function public.wallet_apply(uuid, text, numeric) to authenticated;

-- ========== b) Funções chamáveis sem login ==========

-- O Supabase libera toda função nova para "anon"; "revoke ... from public" não tira isso.
-- Mantém exatamente o acesso atual de quem está logado e do service_role.
do $$
declare
  f record;
  had_auth boolean;
  had_service boolean;
begin
  for f in
    select p.oid, p.oid::regprocedure as sig
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.prokind = 'f'
      and pg_get_userbyid(p.proowner) = current_user
      and p.proname not in ('is_admin', 'is_manager', 'is_consultant')
      and not exists (
        select 1 from pg_depend d
        where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e'
      )
  loop
    had_auth := has_function_privilege('authenticated', f.oid, 'execute');
    had_service := has_function_privilege('service_role', f.oid, 'execute');
    execute format('revoke execute on function %s from public, anon', f.sig);
    if had_auth then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
    if had_service then
      execute format('grant execute on function %s to service_role', f.sig);
    end if;
  end loop;

  -- Internas: só o servidor (Edge Functions) pode chamar.
  for f in
    select p.oid::regprocedure as sig
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace
      and p.proname in ('admin_finish_manager_setup', 'service_attach_consultant', '_send_profit_push')
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;

-- Funções criadas daqui para frente já nascem fechadas para visitantes.
alter default privileges in schema public revoke execute on functions from anon;

-- ========== CONFIRA O RESULTADO ==========
-- Quem tem cargo hoje. Se aparecer alguém que você não reconhece, remova o cargo.
select email, display_name, is_admin, is_manager, is_consultant, player_credits, created_at
from public.profiles
where is_admin or is_manager or is_consultant
order by is_admin desc, is_manager desc, created_at;
