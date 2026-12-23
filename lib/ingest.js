// Carga de datos de una empresa: cuentas y movimientos, desde CSV (Administración → Datos) o desde la API
// de integración (/api/ingest/...). Valida fila por fila, informa los errores y corre las reglas al final.
import { all, batch } from "./db.js";
import { runRules } from "./rules.js";

export const TX_KINDS = ["cash_in", "cash_out", "compra", "pago", "ajuste", "transferencia"];
export const TX_STATUS = ["aprobada", "pendiente", "rechazada", "reversada"];
export const ACC_KINDS = ["cliente", "comercio", "corporativo", "interna"];
export const MAX_ROWS = 20000;

const KIND_ALIAS = { cashin: "cash_in", "cash-in": "cash_in", recaudo: "cash_in", deposito: "cash_in", cashout: "cash_out", "cash-out": "cash_out", retiro: "cash_out", dispersion: "cash_out", purchase: "compra", payment: "pago", adjustment: "ajuste", transfer: "transferencia" };
const STATUS_ALIAS = { approved: "aprobada", ok: "aprobada", exitosa: "aprobada", pending: "pendiente", rejected: "rechazada", declined: "rechazada", fallida: "rechazada", reversed: "reversada", reverso: "reversada" };

const pick = (r, ...keys) => { for (const k of keys) if (r[k] != null && String(r[k]).trim() !== "") return String(r[k]).trim(); return ""; };

/** Monto en formato de máquina ("125000" o "125000.50", también número) → unidades mínimas. */
export function toMinor(v, decimals) {
  if (typeof v === "number") return Number.isFinite(v) ? Math.round(v * 10 ** decimals) : null;
  const s = String(v ?? "").trim().replace(/\s/g, "");
  if (!/^-?\d+(\.\d+)?$/.test(s)) return null;
  return Math.round(Number(s) * 10 ** decimals);
}

/** Fecha ISO con zona, o "AAAA-MM-DD[ HH:MM[:SS]]" en hora local de la empresa → ISO UTC. */
export function toUtcIso(v, tz) {
  const s = String(v ?? "").trim();
  if (!s) return null;
  if (/[zZ]|[+-]\d{2}:?\d{2}$/.test(s) && s.includes("T")) {
    const d = new Date(s);
    return Number.isNaN(d.getTime()) ? null : d.toISOString();
  }
  const m = s.match(/^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/);
  if (!m) return null;
  const utc = Date.UTC(+m[1], +m[2] - 1, +m[3], +(m[4] ?? 0), +(m[5] ?? 0), +(m[6] ?? 0)) - Number(tz) * 60000;
  const d = new Date(utc);
  return Number.isNaN(d.getTime()) ? null : d.toISOString();
}

async function accountMap(tid) {
  const rows = await all("SELECT id, code FROM accounts WHERE tenant_id = ?", tid);
  return new Map(rows.map((r) => [r.code, r.id]));
}

export async function ingestAccounts(tenant, rows) {
  if (rows.length > MAX_ROWS) throw new Error(`Máximo ${MAX_ROWS} filas por carga.`);
  const errors = [], stmts = [];
  rows.forEach((r, i) => {
    const code = pick(r, "codigo", "code", "cuenta", "id").slice(0, 80);
    const name = pick(r, "nombre", "name").slice(0, 160) || code;
    const kind = (pick(r, "tipo", "kind") || "cliente").toLowerCase();
    const balance = toMinor(pick(r, "saldo", "balance") || "0", tenant.decimals);
    const thrRaw = pick(r, "umbral", "threshold");
    const threshold = thrRaw ? toMinor(thrRaw, tenant.decimals) : null;
    if (!code) return errors.push(`Fila ${i + 2}: falta el código de la cuenta.`);
    if (!ACC_KINDS.includes(kind)) return errors.push(`Fila ${i + 2}: tipo "${kind}" no válido (${ACC_KINDS.join(", ")}).`);
    if (balance == null || (thrRaw && threshold == null)) return errors.push(`Fila ${i + 2}: saldo o umbral no es un número.`);
    stmts.push([
      `INSERT INTO accounts (tenant_id, code, name, kind, balance, threshold) VALUES (?, ?, ?, ?, ?, ?)
       ON CONFLICT(tenant_id, code) DO UPDATE SET name = excluded.name, kind = excluded.kind, balance = excluded.balance, threshold = excluded.threshold`,
      [tenant.id, code, name, kind, balance, threshold],
    ]);
  });
  if (stmts.length) await batch(stmts);
  const alertas = stmts.length ? await runRules(tenant, new Date(0).toISOString()) : 0;
  return { ok: stmts.length, errors: errors.slice(0, 50), errorCount: errors.length, alertas };
}

export async function ingestTransactions(tenant, rows) {
  if (rows.length > MAX_ROWS) throw new Error(`Máximo ${MAX_ROWS} filas por carga.`);
  const errors = [], valid = [];
  for (const [i, r] of rows.entries()) {
    const line = `Fila ${i + 2}`;
    const ext = pick(r, "id", "ext_id", "id_externo", "transaccion").slice(0, 120);
    const ts = toUtcIso(pick(r, "fecha", "ts", "timestamp", "date"), tenant.tz);
    let kind = pick(r, "tipo", "kind", "type").toLowerCase();
    kind = KIND_ALIAS[kind] ?? kind;
    let status = (pick(r, "estado", "status") || "aprobada").toLowerCase();
    status = STATUS_ALIAS[status] ?? status;
    const amount = toMinor(pick(r, "monto", "amount", "valor"), tenant.decimals);
    const acc = pick(r, "cuenta", "account", "codigo_cuenta").slice(0, 80);
    if (!ext) { errors.push(`${line}: falta el id del movimiento.`); continue; }
    if (!ts) { errors.push(`${line}: fecha no válida (use AAAA-MM-DD HH:MM o ISO 8601).`); continue; }
    if (!TX_KINDS.includes(kind)) { errors.push(`${line}: tipo "${kind}" no válido (${TX_KINDS.join(", ")}).`); continue; }
    if (!TX_STATUS.includes(status)) { errors.push(`${line}: estado "${status}" no válido.`); continue; }
    if (amount == null) { errors.push(`${line}: el monto no es un número (use punto para decimales, sin separador de miles).`); continue; }
    if (!acc) { errors.push(`${line}: falta la cuenta.`); continue; }
    valid.push({
      ext, ts, kind, status, amount, acc,
      channel: pick(r, "canal", "channel").slice(0, 60),
      method: pick(r, "metodo", "method", "medio_de_pago").slice(0, 60),
      counterparty: pick(r, "contraparte", "counterparty", "comercio", "beneficiario").slice(0, 160),
      reference: pick(r, "referencia", "reference", "soporte").slice(0, 160),
      promo: pick(r, "codigo_promo", "promo", "promo_code").slice(0, 60).toUpperCase(),
    });
  }
  if (valid.length) {
    // Cuentas que no existen se crean con el código como nombre (luego se completan con la carga de cuentas).
    const map = await accountMap(tenant.id);
    const nuevas = [...new Set(valid.map((v) => v.acc))].filter((c) => !map.has(c));
    if (nuevas.length) {
      await batch(nuevas.map((c) => ["INSERT OR IGNORE INTO accounts (tenant_id, code, name) VALUES (?, ?, ?)", [tenant.id, c, c]]));
      for (const [k, v] of await accountMap(tenant.id)) map.set(k, v);
    }
    await batch(valid.map((v) => [
      `INSERT INTO transactions (tenant_id, ext_id, ts, kind, channel, method, amount, account_id, counterparty, status, reference, promo_code)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT(tenant_id, ext_id) DO UPDATE SET ts = excluded.ts, kind = excluded.kind, channel = excluded.channel, method = excluded.method,
         amount = excluded.amount, account_id = excluded.account_id, counterparty = excluded.counterparty, status = excluded.status,
         reference = excluded.reference, promo_code = excluded.promo_code`,
      [tenant.id, v.ext, v.ts, v.kind, v.channel, v.method, v.amount, map.get(v.acc), v.counterparty, v.status, v.reference, v.promo],
    ]));
  }
  const since = valid.reduce((m, v) => (v.ts < m ? v.ts : m), "9999");
  // Las reglas miran también un día antes (ráfagas y duplicados que cruzan la carga anterior).
  const alertas = valid.length ? await runRules(tenant, new Date(new Date(since).getTime() - 86400000).toISOString()) : 0;
  return { ok: valid.length, errors: errors.slice(0, 50), errorCount: errors.length, alertas };
}
