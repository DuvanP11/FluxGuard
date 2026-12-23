// Consultas de los módulos. Todas reciben la empresa (t) y filtran por t.id: un usuario nunca ve otra empresa.
import { all, one } from "./db.js";
import { daysBetween, localDay } from "./format.js";

export const PAGE = 50;
const like = (q) => `%${String(q).replace(/[%_\\]/g, (c) => "\\" + c)}%`;

function txWhere(t, rng, f = {}) {
  const w = ["t.tenant_id = ?", "t.ts >= ?", "t.ts < ?"];
  const a = [t.id, rng.fromUtc, rng.toUtc];
  if (f.kind) { w.push("t.kind = ?"); a.push(f.kind); }
  if (f.kinds) { w.push(`t.kind IN (${f.kinds.map(() => "?").join(",")})`); a.push(...f.kinds); }
  if (f.status) { w.push("t.status = ?"); a.push(f.status); }
  if (f.channel) { w.push("(t.channel = ? OR t.method = ?)"); a.push(f.channel, f.channel); }
  if (f.account) { w.push("t.account_id = ?"); a.push(Number(f.account)); }
  if (f.q) {
    w.push("(t.ext_id LIKE ? ESCAPE '\\' OR a.code LIKE ? ESCAPE '\\' OR a.name LIKE ? ESCAPE '\\' OR t.counterparty LIKE ? ESCAPE '\\' OR t.reference LIKE ? ESCAPE '\\')");
    a.push(...Array(5).fill(like(f.q)));
  }
  return { sql: w.join(" AND "), args: a };
}

export async function txSummary(t, rng, f = {}) {
  const { sql, args } = txWhere(t, rng, f);
  const r = await one(
    `SELECT COUNT(*) AS n,
            COALESCE(SUM(CASE WHEN t.status = 'aprobada' THEN t.amount END), 0) AS total,
            COALESCE(SUM(CASE WHEN t.status = 'aprobada' THEN 1 END), 0) AS aprobadas,
            COALESCE(SUM(CASE WHEN t.status = 'pendiente' THEN 1 END), 0) AS pendientes,
            COALESCE(SUM(CASE WHEN t.status = 'pendiente' THEN t.amount END), 0) AS monto_pendiente,
            COALESCE(SUM(CASE WHEN t.status = 'rechazada' THEN 1 END), 0) AS rechazadas,
            COALESCE(SUM(CASE WHEN t.status = 'reversada' THEN 1 END), 0) AS reversadas,
            COUNT(DISTINCT t.account_id) AS cuentas
       FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id WHERE ${sql}`,
    ...args,
  );
  const n = Number(r.n), ap = Number(r.aprobadas);
  return { ...Object.fromEntries(Object.entries(r).map(([k, v]) => [k, Number(v)])), promedio: ap ? Math.round(Number(r.total) / ap) : 0, n };
}

/** Serie diaria (días sin movimientos en 0). Monto aprobado y cantidad. */
export async function txDaily(t, rng, f = {}) {
  const { sql, args } = txWhere(t, rng, f);
  const rows = await all(
    `SELECT ${localDay("t.ts", t.tz)} AS d, COUNT(*) AS n, COALESCE(SUM(CASE WHEN t.status = 'aprobada' THEN t.amount END), 0) AS total
       FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id WHERE ${sql} GROUP BY d`,
    ...args,
  );
  const m = new Map(rows.map((r) => [r.d, r]));
  return daysBetween(rng.desde, rng.hasta).map((d) => ({ d, n: Number(m.get(d)?.n ?? 0), total: Number(m.get(d)?.total ?? 0) }));
}

/** Desglose por un campo (canal, método, contraparte, estado). Top 7 + "Otros". */
export async function txBy(t, rng, f, field, top = 7) {
  const col = { channel: "t.channel", method: "t.method", counterparty: "t.counterparty", status: "t.status", kind: "t.kind" }[field];
  const { sql, args } = txWhere(t, rng, f);
  const rows = await all(
    `SELECT COALESCE(NULLIF(${col}, ''), 'Sin dato') AS k, COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total
       FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id WHERE ${sql} GROUP BY k ORDER BY total DESC`,
    ...args,
  );
  const head = rows.slice(0, top).map((r) => ({ k: r.k, n: Number(r.n), total: Number(r.total) }));
  const rest = rows.slice(top);
  if (rest.length) head.push({ k: "Otros", n: rest.reduce((s, r) => s + Number(r.n), 0), total: rest.reduce((s, r) => s + Number(r.total), 0) });
  return head;
}

export async function txList(t, rng, f = {}, page = 1) {
  const { sql, args } = txWhere(t, rng, f);
  const total = Number((await one(`SELECT COUNT(*) AS n FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id WHERE ${sql}`, ...args)).n);
  const p = Math.max(1, Math.min(Number(page) || 1, Math.ceil(total / PAGE) || 1));
  const rows = await all(
    `SELECT t.*, a.code AS acc_code, a.name AS acc_name, a.blocked AS acc_blocked,
            (SELECT COUNT(*) FROM alerts x WHERE x.tenant_id = t.tenant_id AND x.tx_id = t.id AND x.status IN ('abierta','en_revision')) AS alertas
       FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id WHERE ${sql}
      ORDER BY t.ts DESC LIMIT ${PAGE} OFFSET ${(p - 1) * PAGE}`,
    ...args,
  );
  return { rows, total, page: p, pages: Math.max(1, Math.ceil(total / PAGE)) };
}

export async function alertsList(t, f = {}, page = 1) {
  const w = ["x.tenant_id = ?"], a = [t.id];
  if (f.module) { w.push("x.module = ?"); a.push(f.module); }
  if (f.status === "pendientes") w.push("x.status IN ('abierta','en_revision')");
  else if (f.status) { w.push("x.status = ?"); a.push(f.status); }
  if (f.severity) { w.push("x.severity = ?"); a.push(f.severity); }
  if (f.rule) { w.push("x.rule = ?"); a.push(f.rule); }
  if (f.q) { w.push("(ac.code LIKE ? ESCAPE '\\' OR ac.name LIKE ? ESCAPE '\\' OR x.detail LIKE ? ESCAPE '\\')"); a.push(like(f.q), like(f.q), like(f.q)); }
  const where = w.join(" AND ");
  const total = Number((await one(`SELECT COUNT(*) AS n FROM alerts x LEFT JOIN accounts ac ON ac.id = x.account_id WHERE ${where}`, ...a)).n);
  const p = Math.max(1, Math.min(Number(page) || 1, Math.ceil(total / PAGE) || 1));
  const rows = await all(
    `SELECT x.*, ac.code AS acc_code, ac.name AS acc_name, ac.blocked AS acc_blocked, tx.ts AS tx_ts, tx.ext_id AS tx_ext, tx.kind AS tx_kind
       FROM alerts x LEFT JOIN accounts ac ON ac.id = x.account_id LEFT JOIN transactions tx ON tx.id = x.tx_id
      WHERE ${where}
      ORDER BY CASE x.status WHEN 'abierta' THEN 0 WHEN 'en_revision' THEN 1 ELSE 2 END,
               CASE x.severity WHEN 'alta' THEN 0 WHEN 'media' THEN 1 ELSE 2 END, x.created_at DESC, x.id DESC
      LIMIT ${PAGE} OFFSET ${(p - 1) * PAGE}`,
    ...a,
  );
  return { rows, total, page: p, pages: Math.max(1, Math.ceil(total / PAGE)) };
}

export async function alertCounts(t, module = null) {
  const rows = await all(
    `SELECT severity, status, COUNT(*) AS n FROM alerts WHERE tenant_id = ?${module ? " AND module = ?" : ""} GROUP BY severity, status`,
    ...(module ? [t.id, module] : [t.id]),
  );
  const out = { pendientes: 0, alta: 0, media: 0, baja: 0, cerradas: 0, total: 0 };
  for (const r of rows) {
    const n = Number(r.n);
    out.total += n;
    if (r.status === "abierta" || r.status === "en_revision") { out.pendientes += n; out[r.severity] += n; }
    else out.cerradas += n;
  }
  return out;
}

export async function accountsList(t, f = {}, page = 1) {
  const umbral = Number(f.umbral ?? 0);
  const w = ["a.tenant_id = ?"], args = [t.id];
  if (f.kind) { w.push("a.kind = ?"); args.push(f.kind); }
  if (f.over) { w.push("a.balance > COALESCE(a.threshold, ?)"); args.push(umbral); }
  if (f.blocked) w.push("a.blocked = 1");
  if (f.q) { w.push("(a.code LIKE ? ESCAPE '\\' OR a.name LIKE ? ESCAPE '\\')"); args.push(like(f.q), like(f.q)); }
  const where = w.join(" AND ");
  const total = Number((await one(`SELECT COUNT(*) AS n FROM accounts a WHERE ${where}`, ...args)).n);
  const p = Math.max(1, Math.min(Number(page) || 1, Math.ceil(total / PAGE) || 1));
  const rows = await all(
    `SELECT a.*, (a.balance > COALESCE(a.threshold, ?)) AS sobre FROM accounts a WHERE ${where} ORDER BY a.balance DESC LIMIT ${PAGE} OFFSET ${(p - 1) * PAGE}`,
    umbral, ...args,
  );
  return { rows, total, page: p, pages: Math.max(1, Math.ceil(total / PAGE)) };
}

export async function balancesSummary(t, umbral) {
  const r = await one(
    `SELECT COUNT(*) AS cuentas, COALESCE(SUM(balance), 0) AS total,
            COALESCE(SUM(CASE WHEN balance > COALESCE(threshold, ?) THEN 1 END), 0) AS sobre,
            COALESCE(SUM(CASE WHEN blocked = 1 THEN 1 END), 0) AS bloqueadas
       FROM accounts WHERE tenant_id = ?`,
    umbral, t.id,
  );
  const byKind = await all("SELECT kind AS k, COUNT(*) AS n, COALESCE(SUM(balance), 0) AS total FROM accounts WHERE tenant_id = ? GROUP BY kind ORDER BY total DESC", t.id);
  return { ...Object.fromEntries(Object.entries(r).map(([k, v]) => [k, Number(v)])), byKind: byKind.map((x) => ({ k: x.k, n: Number(x.n), total: Number(x.total) })) };
}

export const accountOptions = (t) => all("SELECT id, code, name, kind FROM accounts WHERE tenant_id = ? ORDER BY kind, name LIMIT 2000", t.id);
