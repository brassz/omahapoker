-- SEGURANÇA 2 de 2 — rode só DEPOIS de:
--   1) rodar security-1-protect-profiles.sql;
--   2) publicar o site novo (js/auth.js, js/gate.js e jogos/).
--
-- Fecha a gravação direta do saldo pelo navegador: daqui em diante o saldo só muda por
-- wallet_apply (jogos), PIX, saque e painel admin.
-- Quem estiver com a página antiga aberta verá erro ao apostar até recarregar.

do $$
begin
  if to_regprocedure('public.wallet_apply(uuid,text,numeric)') is null then
    raise exception 'Rode antes o security-1-protect-profiles.sql';
  end if;
end $$;

-- Mesma lista do passo 1, sem player_credits.
create or replace function public.profiles_client_columns()
returns text[]
language sql
immutable
as $$
  select array[
    'display_name', 'phone', 'updated_at',
    'hands_played', 'hands_won', 'hands_lost', 'hands_folded'
  ]::text[];
$$;

select 'Saldo protegido' as resultado;
