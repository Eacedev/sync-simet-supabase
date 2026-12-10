-- Disparo e vigia da coleta SIMET a partir do proprio Supabase.
--
-- POR QUE: o `schedule` do GitHub Actions nao tem horario garantido. Medido de
-- out/2026 a dez/2026: o disparo das 00:40 UTC chegava 4h30 a 16h depois, e
-- entre 02/12 e 08/12 nao chegou nenhum. Como a API do SIMET so guarda 24h,
-- cada disparo perdido e um dia perdido em definitivo, e o alerta do workflow
-- nao dispara quando o workflow nem roda.
--
-- COMO: o pg_cron chama a API do GitHub pedindo um `workflow_dispatch`, que
-- comeca em segundos (a fila atrasada e so a do `schedule`). O job continua
-- rodando no Actions, sem mudanca. O vigia confere o RESULTADO (o dia esta
-- gravado?) e nao a execucao, entao cobre disparo perdido, falha de coleta e
-- gravacao interrompida pelo mesmo caminho: dispara de novo. Reexecutar e
-- seguro porque o upsert e idempotente.
--
-- PRE-REQUISITO: um token do GitHub no Vault (ver o fim do arquivo). Sem ele
-- simet_disparar_sync() levanta erro, que aparece em cron.job_run_details.
--
-- O `schedule` do workflow continua como reserva caso o pg_cron pare; quando
-- ele chega com o dia ja gravado, o job sai sem coletar (SIMET_PULAR_SE_COMPLETO).

-- O dia so conta como gravado se as DUAS tabelas estao completas. O sync.mjs
-- grava a agregada inteira antes de comecar o detalhe, entao:
--   agregada parcial          -> detalhe vazio            -> incompleto
--   agregada ok, detalhe parcial -> detalhe < agregada    -> incompleto
-- Ambas tem indice em `dia`; a contagem de um dia leva milissegundos.
create or replace function public.simet_dia_completo(p_dia date)
returns boolean
language sql
stable
set search_path = ''
as $$
  select a.n > 0 and d.n >= a.n
    from (select count(*) n from public.medicoes_simet         where dia = p_dia) a,
         (select count(*) n from public.medicoes_simet_detalhe where dia = p_dia) d
$$;

-- Chamada a API do GitHub com o token do Vault. O pg_net e assincrono: devolve
-- o id da requisicao, e a resposta (204 = aceito) aparece em net._http_response
-- por 6h. Um 401/403 ali quer dizer token vencido ou sem permissao.
create or replace function public.simet_github(p_caminho text, p_corpo jsonb)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_token text;
begin
  select decrypted_secret into v_token
    from vault.decrypted_secrets
   where name = 'github_token_sync_simet';
  if v_token is null then
    raise exception 'Segredo github_token_sync_simet ausente no Vault (ver sql/004)';
  end if;

  return net.http_post(
    url     := 'https://api.github.com/repos/Eacedev/sync-simet-supabase' || p_caminho,
    body    := p_corpo,
    headers := jsonb_build_object(
      'Authorization',        'Bearer ' || v_token,
      'Accept',               'application/vnd.github+json',
      'X-GitHub-Api-Version', '2022-11-28',
      'User-Agent',           'supabase-pg-cron',
      'Content-Type',         'application/json'
    )
  );
end;
$$;

-- Verifica o dia UTC anterior; se nao estiver gravado, dispara a coleta.
-- A partir das 12:00 UTC tambem abre uma issue: a essa altura ja houve 4
-- tentativas e restam ~12h antes de o dia sair da API. O alerta do proprio
-- workflow so cobre o caso em que ele roda e falha; este cobre o caso em que
-- ele nem roda. Ha no maximo 2 checagens com alerta por dia (12h e 21h).
create or replace function public.simet_vigia()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_agora timestamp := now() at time zone 'utc';
  v_dia   date      := v_agora::date - 1;
  v_alertar boolean := extract(hour from v_agora) >= 12;
begin
  if public.simet_dia_completo(v_dia) then
    return format('%s gravado; nada a fazer', v_dia);
  end if;

  -- o workflow tem `concurrency`: se uma execucao ainda estiver rodando, esta
  -- entra na fila em vez de correr em paralelo
  perform public.simet_github(
    '/actions/workflows/sync.yml/dispatches',
    '{"ref":"main"}'::jsonb
  );

  if v_alertar then
    perform public.simet_github('/issues', jsonb_build_object(
      'title',  format('Vigia: dia %s ainda não gravado no Supabase', v_dia),
      'labels', jsonb_build_array('sync-simet'),
      'body',   format(
        E'Às %s UTC o dia %s ainda não estava completo em medicoes_simet / medicoes_simet_detalhe.\n\n'
        'O vigia disparou a coleta de novo. Confira a aba Actions: se não houver execução recente, '
        'o disparo falhou (veja net._http_response no Supabase, token vencido é a causa mais provável).\n\n'
        'A API do SIMET só devolve esse dia até %s 00:00 UTC. Depois disso não há backfill.',
        to_char(v_agora, 'YYYY-MM-DD HH24:MI'), v_dia, v_dia + 2)
    ));
  end if;

  return format('%s incompleto; coleta disparada%s', v_dia,
                case when v_alertar then ' e issue aberta' else '' end);
end;
$$;

-- Estas funcoes ficam em `public`, que o PostgREST expoe: sem o revoke,
-- qualquer um com a anon key poderia disparar o workflow via /rpc.
revoke execute on function public.simet_dia_completo(date)  from public, anon, authenticated;
revoke execute on function public.simet_github(text, jsonb)  from public, anon, authenticated;
revoke execute on function public.simet_vigia()              from public, anon, authenticated;

-- 00:40 UTC (21:40 BRT): disparo principal, logo apos o dia UTC fechar.
-- Depois, checagens. A das 07:00 existe para o dia estar gravado antes dos
-- REFRESH das matviews (08:00 UTC); as de 12:00 e 21:00 tambem alertam.
select cron.schedule('simet-sync-disparo', '40 0 * * *', $$select public.simet_vigia()$$);
select cron.schedule('simet-sync-vigia', '0 3,7,12,18,21 * * *', $$select public.simet_vigia()$$);

-- ---------------------------------------------------------------------------
-- TOKEN DO GITHUB (feito a mao, uma vez, fora deste arquivo):
--
-- 1. GitHub > Settings > Developer settings > Fine-grained tokens > Generate.
--    Resource owner: Eacedev. Repository access: only sync-simet-supabase.
--    Permissions: Actions = Read and write; Issues = Read and write.
--    (Se a organizacao exigir aprovacao de tokens, um admin precisa aprovar.)
-- 2. No SQL Editor do Supabase (nao commitar o token):
--      select vault.create_secret('<token>', 'github_token_sync_simet',
--                                 'Dispara o workflow sync.yml (sql/004)');
--    Para trocar quando vencer:
--      select vault.update_secret(
--        (select id from vault.secrets where name = 'github_token_sync_simet'),
--        '<novo token>');
--
-- O VENCIMENTO DO TOKEN E O PONTO FRACO: vencido, nem o disparo nem o alerta
-- do vigia funcionam, e sobra so o `schedule` atrasado do GitHub. Anote a data.
-- ---------------------------------------------------------------------------

-- Para conferir:
--   select public.simet_vigia();                       -- roda uma checagem agora
--   select id, status_code, content, created
--     from net._http_response order by created desc limit 5;  -- 204 = aceito
--   select j.jobname, d.status, d.return_message, d.start_time
--     from cron.job_run_details d join cron.job j using (jobid)
--    where j.jobname like 'simet-sync-%' order by d.start_time desc limit 10;

-- Para remover:
--   select cron.unschedule('simet-sync-disparo');
--   select cron.unschedule('simet-sync-vigia');
