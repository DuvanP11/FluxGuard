// API de integración: el sistema del cliente envía cuentas o movimientos con una llave (Authorization: Bearer fg_…).
// Acepta JSON ({ "rows": [...] }) o CSV. Sin cookies: la llave identifica a la empresa.
import { NextResponse } from "next/server";
import { one, run } from "@/lib/db";
import { sha256 } from "@/lib/session";
import { parseCsv, normKey } from "@/lib/csv";
import { ingestAccounts, ingestTransactions, MAX_ROWS } from "@/lib/ingest";
import { tenantById } from "@/lib/tenants";
import { clientIp, ipBlocked, logEvent, loginAllowed, recordLogin } from "@/lib/security";

export const runtime = "nodejs";
export const maxDuration = 60;
const MAX_BYTES = 4 * 1024 * 1024;

export async function POST(req, { params }) {
  const { kind } = await params;
  if (!["cuentas", "movimientos"].includes(kind)) return NextResponse.json({ error: "Use /api/ingest/cuentas o /api/ingest/movimientos." }, { status: 404 });
  const ip = clientIp(req.headers);
  if (await ipBlocked(ip)) return NextResponse.json({ error: "Acceso bloqueado." }, { status: 403 });
  // Las llaves inválidas cuentan como intentos fallidos (frena a quien pruebe llaves al azar).
  if (!(await loginAllowed(ip, "api")).ok) return NextResponse.json({ error: "Demasiados intentos. Espera unos minutos." }, { status: 429 });
  const key = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "").trim();
  const k = key.startsWith("fg_") && key.length < 100 ? await one("SELECT id, tenant_id FROM api_keys WHERE key_hash = ? AND active = 1", await sha256(key)) : null;
  if (!k) {
    await recordLogin(ip, "api", false);
    await logEvent({ kind: "api_key_invalida", ip });
    return NextResponse.json({ error: "Llave de API no válida." }, { status: 401 });
  }
  const t = await tenantById(k.tenant_id);
  if (!t?.active) return NextResponse.json({ error: "Empresa desactivada." }, { status: 403 });
  if (await ipBlocked(ip, t.id)) return NextResponse.json({ error: "Acceso bloqueado." }, { status: 403 });
  if (Number(req.headers.get("content-length") || 0) > MAX_BYTES) return NextResponse.json({ error: "Máximo 4 MB por envío." }, { status: 413 });

  const text = await req.text();
  if (text.length > MAX_BYTES) return NextResponse.json({ error: "Máximo 4 MB por envío." }, { status: 413 });
  let rows;
  if ((req.headers.get("content-type") || "").includes("text/csv")) {
    try { rows = parseCsv(text, { maxRows: MAX_ROWS }); } catch (e) { return NextResponse.json({ error: e.message }, { status: 413 }); }
  } else {
    try {
      const body = JSON.parse(text);
      rows = Array.isArray(body) ? body : body?.rows;
    } catch {
      return NextResponse.json({ error: "JSON no válido." }, { status: 400 });
    }
    if (!Array.isArray(rows)) return NextResponse.json({ error: 'Envía { "rows": [ ... ] }.' }, { status: 400 });
    rows = rows.filter((r) => r && typeof r === "object" && !Array.isArray(r))
      .map((r) => Object.fromEntries(Object.entries(r).map(([a, b]) => [normKey(a), b == null ? "" : String(b)])));
  }
  if (!rows.length) return NextResponse.json({ error: "No hay filas." }, { status: 400 });
  if (rows.length > MAX_ROWS) return NextResponse.json({ error: `Máximo ${MAX_ROWS} filas por envío.` }, { status: 413 });

  const r = kind === "cuentas" ? await ingestAccounts(t, rows) : await ingestTransactions(t, rows);
  await run("UPDATE api_keys SET last_used = datetime('now') WHERE id = ?", k.id);
  await logEvent({ tenantId: t.id, kind: "ingesta_api", ip, detail: `${kind}: ${r.ok} filas, ${r.errorCount} errores, ${r.alertas} alertas` });
  return NextResponse.json({ recibidas: rows.length, cargadas: r.ok, alertas_nuevas: r.alertas, errores: r.errors, total_errores: r.errorCount },
    { status: r.ok ? 200 : 422 });
}
