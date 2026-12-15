// ARQUIVO SOMBRIO — recebe os avisos da Kiwify (webhook) e libera ou corta o acesso sozinho.
// Compra aprovada / renovada  -> assinante ativo + e-mail "crie sua senha" para quem ainda não tem conta
// Reembolso / chargeback / assinatura cancelada -> assinante desativado
// A chave secreta fica em Edge Functions > Secrets, com o nome KIWIFY_CHAVE (nunca no código).

const SITE = "https://12345678910116.github.io/arquivo-sombrio/";
const CHAVE = Deno.env.get("KIWIFY_CHAVE") ?? "";
const SB = Deno.env.get("SUPABASE_URL") ?? "";
const KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const H = { apikey: KEY, Authorization: `Bearer ${KEY}`, "Content-Type": "application/json" };

const ATIVA = ["order_approved", "subscription_renewed"];
const DESATIVA = ["order_refunded", "chargeback", "subscription_canceled"];

const json = (dados: unknown, status = 200) =>
  new Response(JSON.stringify(dados), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false, erro: "use POST" }, 405);
  if (!CHAVE || new URL(req.url).searchParams.get("chave") !== CHAVE) return json({ ok: false, erro: "chave inválida" }, 401);

  let b: Record<string, any> = {};
  try { b = await req.json(); } catch { return json({ ok: false, erro: "json inválido" }, 400); }

  const evento = String(b.webhook_event_type ?? "").toLowerCase();
  const status = String(b.order_status ?? "").toLowerCase();
  const email = String(b?.Customer?.email ?? b?.customer?.email ?? b?.email ?? "").trim().toLowerCase();

  let acao = "ignorado";
  if (email) {
    const ativar = ATIVA.includes(evento) || (!evento && status === "paid");
    const desativar = DESATIVA.includes(evento) || (!evento && ["refunded", "chargedback"].includes(status));
    if (ativar || desativar) {
      const r = await fetch(`${SB}/rest/v1/assinantes?on_conflict=email`, {
        method: "POST",
        headers: { ...H, Prefer: "resolution=merge-duplicates,return=minimal" },
        body: JSON.stringify({ email, ativo: ativar, obs: `Kiwify · ${evento || status}` }),
      });
      acao = r.ok ? (ativar ? "ativado" : "desativado") : `erro ao salvar (${r.status})`;
      if (ativar && r.ok) {
        // Convite: só chega para quem ainda não tem conta. Quem já tem conta só entra no site normalmente.
        const c = await fetch(`${SB}/auth/v1/invite?redirect_to=${encodeURIComponent(SITE)}`, {
          method: "POST", headers: H, body: JSON.stringify({ email }),
        });
        acao += c.ok ? " + convite enviado" : (c.status === 422 ? " (já tinha conta)" : ` + convite falhou (${c.status})`);
      }
    }
  } else acao = "sem e-mail";

  await fetch(`${SB}/rest/v1/eventos_kiwify`, {
    method: "POST",
    headers: { ...H, Prefer: "return=minimal" },
    body: JSON.stringify({ evento: evento || status, email, acao, dados: b }),
  }).catch(() => {});

  return json({ ok: true, acao });
});
