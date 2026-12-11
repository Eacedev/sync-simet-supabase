-- simet_sem_medicao: indice duplicado, chamada com timeout real e vigia.
--
-- CONTEXTO: a Edge Function `sync-simet` (fonte em supabase/functions/sync-simet)
-- grava em simet_sem_medicao as escolas que o SIMET aponta como sem medicao. E
-- uma rotina separada do sync.mjs, com o mesmo problema de fundo: a API so
-- guarda 24h, entao dia nao gravado e dia perdido.
--
-- O QUE FALHAVA: o upsert das ~7.500 linhas num comando so estourava o
-- statement_timeout de 8 s do PostgREST ("canceling statement due to statement
-- timeout"), em 10/12 e 11/12/2026 e de forma intermitente desde 17/11. Medido
-- em 11/12: inserir 7.459 linhas leva 2,4 s com o banco ocioso; sob a carga das
-- 12:00 UTC passava de 8 s. A falha era silenciosa: o pg_net desistia da
-- resposta em 5 s (a funcao leva ~30 s), entao o cron registrava sucesso.
--
-- A correcao principal (lotes de 1000 com retry) esta na propria funcao. Aqui
-- fica o que vive no banco.

-- 1. Havia duas UNIQUE identicas em (co_entidade, data_ref). Cada insert
--    mantinha dois indices iguais. A que fica atende o onConflict sozinha.
alter table public.simet_sem_medicao drop constraint if exists unique_entidade_data;

-- 2. Chamada da funcao com timeout de 60 s, para o status real (200/500)
--    ficar em net._http_response. Usa a URL e a service_role do Vault, em vez
--    da anon key escrita no comando do cron.
create or replace function public.simet_chamar_sem_medicao()
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
begin
  return net.http_post(
    url := (select decrypted_secret from vault.decrypted_secrets where name = 'SUPABASE_URL')
           || '/functions/v1/sync-simet',
    body := '{}'::jsonb,
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets
                                      where name = 'SUPABASE_SERVICE_ROLE_KEY'),
      'Content-Type', 'application/json'),
    timeout_milliseconds := 60000
  );
end;
$$;

-- 3. Vigia. A funcao grava data_ref = ontem (dia UTC). As 13:00 UTC, se o dia
--    nao estiver la, chama a funcao de novo; as 14:00 UTC, se ainda faltar,
--    abre issue no repositorio sync-simet-supabase (mesmo token do sql/004).
--    Basta existir alguma linha: a funcao grava em lotes, mas um lote que
--    falha derruba a execucao e a proxima reexecucao completa o resto.
create or replace function public.simet_vigia_sem_medicao()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_agora timestamp := now() at time zone 'utc';
  v_dia   date      := v_agora::date - 1;
begin
  if exists (select 1 from public.simet_sem_medicao where data_ref = v_dia) then
    return format('simet_sem_medicao: %s gravado', v_dia);
  end if;

  if extract(hour from v_agora) < 14 then
    perform public.simet_chamar_sem_medicao();
    return format('simet_sem_medicao: %s ausente; funcao chamada de novo', v_dia);
  end if;

  perform public.simet_github('/issues', jsonb_build_object(
    'title',  format('Vigia: simet_sem_medicao sem o dia %s', v_dia),
    'labels', jsonb_build_array('sync-simet'),
    'body',   format(
      E'Às %s UTC a tabela simet_sem_medicao ainda não tinha data_ref = %s, mesmo depois de a '
      'Edge Function sync-simet ser chamada às 12:00 e de novo às 13:00 UTC.\n\n'
      'Veja os logs da função no painel do Supabase (Edge Functions > sync-simet > Logs). '
      'Para tentar de novo: select public.simet_chamar_sem_medicao();\n\n'
      'O endpoint do SIMET só devolve as últimas 24h.',
      to_char(v_agora, 'YYYY-MM-DD HH24:MI'), v_dia)
  ));
  return format('simet_sem_medicao: %s ausente; issue aberta', v_dia);
end;
$$;

revoke execute on function public.simet_chamar_sem_medicao() from public, anon, authenticated;
revoke execute on function public.simet_vigia_sem_medicao()  from public, anon, authenticated;

-- O job existente passa a chamar pela funcao (antes: net.http_post inline com
-- a anon key e o timeout padrao de 5 s). Horario mantido: 12:00 UTC.
select cron.alter_job(
  (select jobid from cron.job where jobname = 'sync-simet-diario'),
  command := 'select public.simet_chamar_sem_medicao()'
);

select cron.schedule('simet-sem-medicao-vigia', '0 13,14 * * *',
                     $$select public.simet_vigia_sem_medicao()$$);

-- Para conferir:
--   select data_ref, count(*) from simet_sem_medicao
--    group by data_ref order by data_ref desc limit 5;
--   select status_code, left(content, 200), created
--     from net._http_response order by created desc limit 5;

-- Para desfazer o vigia:
--   select cron.unschedule('simet-sem-medicao-vigia');
