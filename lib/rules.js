// Motor de reglas de FluxGuard. Cada regla es una consulta SQL sobre los movimientos de UNA empresa que
// produce alertas. Las alertas llevan una clave "dedupe": correr las reglas dos veces no las duplica.
// Los umbrales los ajusta cada empresa en Administración → Reglas (tenants.settings.reglas).
import { all, one, run } from "./db.js";
import { localDay, localHour } from "./format.js";

/** Parámetros por defecto. Los montos están en unidades mínimas de la moneda (COP sin decimales). */
export const DEFAULTS = {
  cashout_monto: 5_000_000,
  cashin_monto: 10_000_000,
  velocidad_n: 5,
  velocidad_min: 60,
  fraccion_n: 3,
  fraccion_pct: 85,
  saldo_umbral: 20_000_000,
  horario_desde: 0,
  horario_hasta: 5,
  horario_monto: 1_000_000,
  duplicado_seg: 120,
  compra_multiplo: 4,
  rechazos_n: 3,
  promo_n: 3,
};

export const RULES = [
  { id: "cashout_alto", name: "Cash out de alto monto", module: "cashout", severity: "alta",
    desc: "Retiro igual o mayor al monto máximo.", params: ["cashout_monto"] },
  { id: "fraccionamiento", name: "Fraccionamiento de retiros", module: "cashout", severity: "alta",
    desc: "Varios retiros el mismo día, cada uno justo por debajo del monto máximo.", params: ["fraccion_n", "fraccion_pct"] },
  { id: "velocidad", name: "Retiros en ráfaga", module: "cashout", severity: "media",
    desc: "Demasiados retiros de una cuenta en poco tiempo.", params: ["velocidad_n", "velocidad_min"] },
  { id: "cashin_alto", name: "Cash in de alto monto", module: "cashin", severity: "media",
    desc: "Ingreso igual o mayor al monto de revisión.", params: ["cashin_monto"] },
  { id: "creacion_dinero", name: "Creación de dinero", module: "saldos", severity: "alta",
    desc: "Ajuste positivo de saldo sin referencia que lo respalde.", params: [] },
  { id: "saldo_umbral", name: "Saldo sobre el umbral", module: "saldos", severity: "media",
    desc: "Cuenta con saldo por encima de su umbral (o del umbral general).", params: ["saldo_umbral"] },
  { id: "compra_inusual", name: "Compra inusual", module: "compras", severity: "media",
    desc: "Compra varias veces mayor que el promedio de la cuenta.", params: ["compra_multiplo"] },
  { id: "horario", name: "Movimiento en horario atípico", module: "auditorias", severity: "media",
    desc: "Retiro, compra o transferencia de madrugada por encima del monto indicado.", params: ["horario_desde", "horario_hasta", "horario_monto"] },
  { id: "duplicado", name: "Posible duplicado", module: "auditorias", severity: "media",
    desc: "Mismo monto, misma cuenta y mismo tipo en pocos segundos.", params: ["duplicado_seg"] },
  { id: "pagos_rechazados", name: "Pagos rechazados repetidos", module: "pagos", severity: "media",
    desc: "Varios pagos rechazados de la misma cuenta en un día.", params: ["rechazos_n"] },
  { id: "promo_abuso", name: "Uso repetido de código promocional", module: "pagos", severity: "baja",
    desc: "La misma cuenta usa el mismo código varias veces.", params: ["promo_n"] },
  { id: "cuenta_bloqueada", name: "Movimiento en cuenta bloqueada", module: "bloqueos", severity: "alta",
    desc: "Movimiento aprobado en una cuenta que está bloqueada.", params: [] },
];
export const RULE_BY_ID = Object.fromEntries(RULES.map((r) => [r.id, r]));

export const PARAM_LABEL = {
  cashout_monto: ["Monto máximo de cash out", "money"],
  cashin_monto: ["Monto de revisión de cash in", "money"],
  velocidad_n: ["Retiros en ráfaga (cantidad)", "int"],
  velocidad_min: ["Ventana de la ráfaga (minutos)", "int"],
  fraccion_n: ["Retiros fraccionados en un día (cantidad)", "int"],
  fraccion_pct: ["Cerca del máximo desde (% del monto)", "int"],
  saldo_umbral: ["Umbral general de saldo", "money"],
  horario_desde: ["Horario atípico desde (hora)", "int"],
  horario_hasta: ["Horario atípico hasta (hora)", "int"],
  horario_monto: ["Monto mínimo en horario atípico", "money"],
  duplicado_seg: ["Ventana de duplicado (segundos)", "int"],
  compra_multiplo: ["Compra inusual: veces el promedio", "int"],
  rechazos_n: ["Pagos rechazados en un día (cantidad)", "int"],
  promo_n: ["Usos del mismo código por cuenta", "int"],
};

export function ruleParams(tenant) {
  const p = { ...DEFAULTS, ...(tenant?.settings?.reglas || {}) };
  for (const k of Object.keys(DEFAULTS)) p[k] = Number(p[k]) || DEFAULTS[k];
  return p;
}
export const disabledRules = (tenant) => new Set(tenant?.settings?.reglas_off || []);

/** Corre todas las reglas activas sobre los movimientos desde `sinceIso`. Devuelve cuántas alertas nuevas. */
export async function runRules(tenant, sinceIso) {
  const tid = tenant.id, tz = tenant.tz ?? tenant.tz_offset ?? -300;
  const p = ruleParams(tenant);
  const off = disabledRules(tenant);
  const day = (c) => localDay(c, tz);
  const found = [];
  const add = (rule, rows, fn) => { if (!off.has(rule)) for (const r of rows) found.push({ rule, ...fn(r) }); };

  add("cashout_alto", await all(
    `SELECT id, account_id, amount FROM transactions WHERE tenant_id = ? AND kind = 'cash_out' AND status != 'rechazada' AND amount >= ? AND ts >= ?`,
    tid, p.cashout_monto, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `cashout_alto:${r.id}`, detail: "Retiro por encima del monto máximo." }));

  add("fraccionamiento", await all(
    `SELECT account_id, ${day("ts")} AS d, COUNT(*) AS n, SUM(amount) AS total FROM transactions
      WHERE tenant_id = ? AND kind = 'cash_out' AND status != 'rechazada' AND ts >= ? AND amount >= ? AND amount < ?
      GROUP BY account_id, d HAVING n >= ?`,
    tid, sinceIso, Math.floor((p.cashout_monto * p.fraccion_pct) / 100), p.cashout_monto, p.fraccion_n,
  ), (r) => ({ acc: r.account_id, amount: r.total, dedupe: `fraccionamiento:${r.account_id}:${r.d}`, detail: `${r.n} retiros cerca del máximo el ${r.d}.` }));

  add("velocidad", await all(
    `SELECT a.account_id, ${day("a.ts")} AS d, MAX(c) AS n FROM (
        SELECT t.account_id, t.ts, (SELECT COUNT(*) FROM transactions x WHERE x.tenant_id = t.tenant_id AND x.account_id = t.account_id
           AND x.kind = 'cash_out' AND x.ts <= t.ts AND x.ts > strftime('%Y-%m-%dT%H:%M:%fZ', t.ts, '-' || ? || ' minutes')) AS c
          FROM transactions t WHERE t.tenant_id = ? AND t.kind = 'cash_out' AND t.ts >= ?) a
      WHERE c >= ? GROUP BY a.account_id, d`,
    p.velocidad_min, tid, sinceIso, p.velocidad_n,
  ), (r) => ({ acc: r.account_id, dedupe: `velocidad:${r.account_id}:${r.d}`, detail: `${r.n} retiros en ${p.velocidad_min} minutos (${r.d}).` }));

  add("cashin_alto", await all(
    `SELECT id, account_id, amount FROM transactions WHERE tenant_id = ? AND kind = 'cash_in' AND status = 'aprobada' AND amount >= ? AND ts >= ?`,
    tid, p.cashin_monto, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `cashin_alto:${r.id}`, detail: "Ingreso por encima del monto de revisión." }));

  add("creacion_dinero", await all(
    `SELECT id, account_id, amount FROM transactions WHERE tenant_id = ? AND kind = 'ajuste' AND amount > 0 AND TRIM(reference) = '' AND ts >= ?`,
    tid, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `creacion_dinero:${r.id}`, detail: "Ajuste positivo sin referencia." }));

  const mes = new Date().toISOString().slice(0, 7);
  add("saldo_umbral", await all(
    `SELECT id, balance FROM accounts WHERE tenant_id = ? AND balance > COALESCE(threshold, ?)`, tid, p.saldo_umbral,
  ), (r) => ({ acc: r.id, amount: r.balance, dedupe: `saldo_umbral:${r.id}:${mes}`, detail: "Saldo por encima del umbral." }));

  add("compra_inusual", await all(
    `SELECT t.id, t.account_id, t.amount, s.prom FROM transactions t JOIN (
        SELECT account_id, AVG(amount) AS prom, COUNT(*) AS n FROM transactions
         WHERE tenant_id = ? AND kind = 'compra' AND status = 'aprobada' GROUP BY account_id) s ON s.account_id = t.account_id
      WHERE t.tenant_id = ? AND t.kind = 'compra' AND t.status = 'aprobada' AND t.ts >= ? AND s.n >= 5 AND t.amount > s.prom * ?`,
    tid, tid, sinceIso, p.compra_multiplo,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `compra_inusual:${r.id}`, detail: `Compra ${Math.round(r.amount / (r.prom || 1))} veces el promedio de la cuenta.` }));

  const desde = p.horario_desde, hasta = p.horario_hasta;
  const hourCond = desde <= hasta ? `BETWEEN ${desde} AND ${hasta}` : `NOT BETWEEN ${hasta + 1} AND ${desde - 1}`;
  add("horario", await all(
    `SELECT id, account_id, amount, kind FROM transactions WHERE tenant_id = ? AND kind IN ('cash_out','compra','transferencia')
       AND status != 'rechazada' AND amount >= ? AND ts >= ? AND ${localHour("ts", tz)} ${hourCond}`,
    tid, p.horario_monto, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `horario:${r.id}`, detail: `Movimiento de madrugada (${r.kind}).` }));

  add("duplicado", await all(
    `SELECT b.id, b.account_id, b.amount, b.kind FROM transactions b JOIN transactions a
        ON a.tenant_id = b.tenant_id AND a.account_id = b.account_id AND a.kind = b.kind AND a.amount = b.amount AND a.id < b.id
       AND (julianday(b.ts) - julianday(a.ts)) * 86400 BETWEEN 0 AND ?
      WHERE b.tenant_id = ? AND b.ts >= ? AND b.status != 'rechazada' AND a.status != 'rechazada' GROUP BY b.id`,
    p.duplicado_seg, tid, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `duplicado:${r.id}`, detail: `Mismo monto y cuenta en menos de ${p.duplicado_seg} s (${r.kind}).` }));

  add("pagos_rechazados", await all(
    `SELECT account_id, ${day("ts")} AS d, COUNT(*) AS n FROM transactions WHERE tenant_id = ? AND kind = 'pago' AND status = 'rechazada' AND ts >= ?
      GROUP BY account_id, d HAVING n >= ?`,
    tid, sinceIso, p.rechazos_n,
  ), (r) => ({ acc: r.account_id, dedupe: `pagos_rechazados:${r.account_id}:${r.d}`, detail: `${r.n} pagos rechazados el ${r.d}.` }));

  add("promo_abuso", await all(
    `SELECT account_id, promo_code, COUNT(*) AS n FROM transactions WHERE tenant_id = ? AND kind = 'pago' AND promo_code != '' AND status = 'aprobada'
      GROUP BY account_id, promo_code HAVING n >= ?`,
    tid, p.promo_n,
  ), (r) => ({ acc: r.account_id, dedupe: `promo_abuso:${r.account_id}:${r.promo_code}`, detail: `Código ${r.promo_code} usado ${r.n} veces.` }));

  add("cuenta_bloqueada", await all(
    `SELECT t.id, t.account_id, t.amount FROM transactions t JOIN blocks b ON b.tenant_id = t.tenant_id AND b.account_id = t.account_id AND b.active = 1
      WHERE t.tenant_id = ? AND t.status = 'aprobada' AND t.ts >= ? AND t.ts >= strftime('%Y-%m-%dT%H:%M:%fZ', b.created_at)`,
    tid, sinceIso,
  ), (r) => ({ tx: r.id, acc: r.account_id, amount: r.amount, dedupe: `cuenta_bloqueada:${r.id}`, detail: "Movimiento aprobado con la cuenta bloqueada." }));

  let nuevas = 0;
  for (const f of found) {
    const meta = RULE_BY_ID[f.rule];
    const r = await run(
      `INSERT OR IGNORE INTO alerts (tenant_id, rule, module, severity, tx_id, account_id, amount, detail, dedupe)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      tid, f.rule, meta.module, meta.severity, f.tx ?? null, f.acc ?? null, f.amount ?? null, f.detail, f.dedupe,
    );
    nuevas += r.changes;
  }
  return nuevas;
}

export async function openAlertsCount(tid, module = null) {
  const r = await one(
    `SELECT COUNT(*) AS n FROM alerts WHERE tenant_id = ? AND status IN ('abierta','en_revision')${module ? " AND module = ?" : ""}`,
    ...(module ? [tid, module] : [tid]),
  );
  return Number(r?.n ?? 0);
}
