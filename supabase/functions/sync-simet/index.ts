import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

// Grava em simet_sem_medicao as escolas que o SIMET aponta como sem medição.
// Disparada pelo pg_cron (job sync-simet-diario) e pelo vigia; ver sql/005 no
// repositório sync-simet-supabase.

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const supabase = createClient(supabaseUrl, supabaseKey);

const API_URL = "https://api.simet.nic.br/school-measures/v1/getLast24HoursMissingInepEACE";

// Chamadas pela API do Supabase têm statement_timeout de 8 s. Gravar as ~7.500
// linhas num comando só estourava esse limite (falhou em 10/12 e 11/12/2026, e
// de forma intermitente desde 17/11): o insert custa ~2,4 s com o banco ocioso e
// passa de 8 s sob carga. Em lotes de 1000 cada comando fica bem abaixo disso.
const LOTE = 1000;
const TENTATIVAS = 3;

const esperar = (ms: number) => new Promise((r) => setTimeout(r, ms));

Deno.serve(async () => {
  try {
    const ontem = new Date();
    ontem.setDate(ontem.getDate() - 1);
    const data_ref = ontem.toISOString().split("T")[0];

    console.log("Buscando dados da API para data:", data_ref);

    const res = await fetch(API_URL, { signal: AbortSignal.timeout(120_000) });

    if (!res.ok) {
      throw new Error(`API retornou status ${res.status}`);
    }

    const lista: { co_entidade: number }[] = await res.json();

    if (!Array.isArray(lista)) {
      throw new Error(`API não devolveu uma lista: ${JSON.stringify(lista).slice(0, 150)}`);
    }

    console.log("Total recebido da API:", lista.length);

    if (lista.length === 0) {
      return new Response(
        JSON.stringify({ ok: true, data_ref, total: 0, mensagem: "Nenhum dado retornado pela API" }),
        { headers: { "Content-Type": "application/json" } }
      );
    }

    // Um co_entidade repetido dentro do mesmo comando faria o ON CONFLICT falhar.
    const unicos = [...new Set(lista.map((item) => item.co_entidade))];
    const registros = unicos.map((co_entidade) => ({ co_entidade, data_ref }));

    for (let i = 0; i < registros.length; i += LOTE) {
      const lote = registros.slice(i, i + LOTE);
      const numero = i / LOTE + 1;
      for (let tentativa = 1; ; tentativa++) {
        // A linha só tem co_entidade e data_ref: em conflito não há o que
        // atualizar, então DO NOTHING (mais barato que DO UPDATE). Reexecutar
        // o mesmo dia continua seguro.
        const { error } = await supabase
          .from("simet_sem_medicao")
          .upsert(lote, { onConflict: "co_entidade,data_ref", ignoreDuplicates: true });
        if (!error) break;
        if (tentativa === TENTATIVAS) {
          throw new Error(`Erro ao salvar o lote ${numero} após ${TENTATIVAS} tentativas: ${error.message}`);
        }
        console.warn(`Lote ${numero}, tentativa ${tentativa} falhou: ${error.message}`);
        await esperar(2000 * tentativa);
      }
    }

    console.log("Salvos com sucesso:", registros.length);

    return new Response(
      JSON.stringify({ ok: true, data_ref, total: registros.length }),
      { headers: { "Content-Type": "application/json" } }
    );

  } catch (err) {
    console.error("Erro:", err);
    return new Response(
      JSON.stringify({ error: String(err) }),
      { status: 500, headers: { "Content-Type": "application/json" } }
    );
  }
});
