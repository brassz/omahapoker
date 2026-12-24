-- Saque com aprovação do admin.
-- Rode no SQL Editor do Supabase e DEPOIS publique a função de pagamento:
--    npx supabase functions deploy cajupay --no-verify-jwt
-- (sem o deploy, a função antiga continua pagando tudo automaticamente)
--
-- O saque espera aprovação quando o VALOR ou o LUCRO do jogador passa do limite.
-- Para mudar o limite, altere v_limit abaixo e rode este arquivo de novo.

-- null = paga automático | 'valor' ou 'lucro' = espera o admin
alter table public.withdrawals
  add column if not exists hold_reason text;

create or replace function public.flag_withdrawal_for_approval()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_limit constant numeric := 300;
  v_profit numeric;
begin
  -- Lucro = saldo + saques pagos - depósitos pagos.
  -- request_withdrawal já descontou este saque do saldo, por isso soma new.amount de volta.
  select
    coalesce((select player_credits from public.profiles where id = new.user_id), 0)
    + new.amount
    + coalesce((select sum(amount) from public.withdrawals
                where user_id = new.user_id and status = 'paid'), 0)
    - coalesce((select sum(amount) from public.deposits
                where user_id = new.user_id and status = 'paid'), 0)
  into v_profit;

  new.hold_reason := case
    when new.amount > v_limit then 'valor'
    when v_profit > v_limit then 'lucro'
  end;
  return new;
end;
$$;

drop trigger if exists withdrawals_flag_approval on public.withdrawals;
create trigger withdrawals_flag_approval
  before insert on public.withdrawals
  for each row execute function public.flag_withdrawal_for_approval();

-- Lista do admin: inclui o motivo da espera e se o PIX já foi enviado.
drop function if exists public.admin_list_withdrawals();

create function public.admin_list_withdrawals()
returns table (
  id uuid,
  user_id uuid,
  amount numeric,
  pix_key text,
  status text,
  created_at timestamptz,
  processed_at timestamptz,
  admin_note text,
  display_name text,
  email text,
  hold_reason text,
  payout_id text
)
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then
    raise exception 'Apenas administradores';
  end if;

  return query
  select
    w.id,
    w.user_id,
    w.amount,
    w.pix_key,
    w.status,
    w.created_at,
    w.processed_at,
    w.admin_note,
    p.display_name,
    p.email,
    w.hold_reason,
    w.payout_id
  from public.withdrawals w
  join public.profiles p on p.id = w.user_id
  order by
    case when w.status = 'pending' then 0 else 1 end,
    w.created_at desc
  limit 200;
end;
$$;

revoke all on function public.admin_list_withdrawals() from public, anon;
grant execute on function public.admin_list_withdrawals() to authenticated;

select 'Aprovação de saque ativa' as resultado;
