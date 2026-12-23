// Automatización de Informes: cada informe arma un Excel (.xlsx) con los datos de la empresa en el rango pedido.
// Los valores de texto se escriben como texto (nunca como fórmula), así que un dato malicioso no se ejecuta en Excel.
import ExcelJS from "exceljs";
import { all } from "./db.js";
import { localDay, fmtDateTime, KIND_LABEL, STATUS_LABEL } from "./format.js";
import { RULE_BY_ID } from "./rules.js";

export const REPORT_GROUPS = [
  { id: "regulatorios", title: "Regulatorios", desc: "Reportes para entes de control", reports: ["regulatorio_trimestral"] },
  { id: "dispersiones", title: "Dispersiones", desc: "Salidas de dinero a cuentas", reports: ["dispersiones"] },
  { id: "recaudos", title: "Recaudos", desc: "Entradas de dinero", reports: ["recaudos"] },
  { id: "contable", title: "Facturación contable", desc: "Libro de movimientos y almacenamiento", reports: ["facturacion_contable", "storage_facturacion"] },
  { id: "corporativa", title: "Facturación corporativa", desc: "Clientes empresariales", reports: ["facturacion_corporativa"] },
  { id: "saldos", title: "Saldos billetera", desc: "Confirmación de saldos de cuentas", reports: ["saldos_billetera"] },
  { id: "auditoria", title: "Auditoría", desc: "Alertas y su gestión", reports: ["alertas"] },
];

export const REPORTS = {
  regulatorio_trimestral: { name: "Reporte trimestral regulatorio", desc: "Totales por mes, tipo de movimiento y canal del trimestre.", period: "trimestre" },
  dispersiones: { name: "Dispersiones", desc: "Detalle de cash out con resumen por canal y estado.", period: "rango" },
  recaudos: { name: "Recaudos", desc: "Detalle de cash in con resumen por canal y por día.", period: "rango" },
  facturacion_contable: { name: "Libro de movimientos por cuenta", desc: "Créditos y débitos por cuenta y por tipo de movimiento.", period: "rango" },
  storage_facturacion: { name: "Facturación de almacenamiento", desc: "Unidades-día por cliente y bodega, con el valor a facturar.", period: "rango" },
  facturacion_corporativa: { name: "Facturación corporativa", desc: "Movimientos y almacenamiento de cada cliente corporativo.", period: "rango" },
  saldos_billetera: { name: "Confirmación de saldos", desc: "Saldo de cada cuenta al momento de generar el informe.", period: "corte" },
  alertas: { name: "Alertas de monitoreo", desc: "Alertas generadas en el rango, con regla, severidad y estado.", period: "rango" },
};

const SEV_LABEL = { alta: "Alta", media: "Media", baja: "Baja" };
const ALERT_LABEL = { abierta: "Abierta", en_revision: "En revisión", cerrada: "Cerrada", descartada: "Descartada" };
const NAVY = "FF0B0A3D", HEAD_TXT = "FFFFFFFF", BAND = "FFF2F3FB";

function sheet(wb, name, columns, rows, t) {
  const ws = wb.addWorksheet(name.slice(0, 31), { views: [{ state: "frozen", ySplit: 1 }] });
  const fmt = Number(t.decimals) > 0 ? "#,##0.00" : "#,##0";
  ws.columns = columns.map((c) => ({ header: c.h, key: c.k, width: c.w ?? Math.max(12, c.h.length + 4), style: c.money ? { numFmt: fmt } : c.int ? { numFmt: "#,##0" } : {} }));
  const head = ws.getRow(1);
  head.font = { bold: true, color: { argb: HEAD_TXT } };
  head.fill = { type: "pattern", pattern: "solid", fgColor: { argb: NAVY } };
  head.alignment = { vertical: "middle" };
  head.height = 20;
  const div = 10 ** Number(t.decimals ?? 0);
  rows.forEach((r, i) => {
    const row = ws.addRow(Object.fromEntries(columns.map((c) => [c.k, c.money ? Number(r[c.k] ?? 0) / div : r[c.k] ?? ""])));
    if (i % 2) row.fill = { type: "pattern", pattern: "solid", fgColor: { argb: BAND } };
  });
  if (rows.length) ws.autoFilter = { from: { row: 1, column: 1 }, to: { row: 1, column: columns.length } };
  return ws;
}

function cover(wb, t, report, rng, user) {
  const ws = wb.addWorksheet("Portada");
  ws.columns = [{ width: 28 }, { width: 60 }];
  ws.addRow(["FluxGuard · " + report.name]).font = { bold: true, size: 14, color: { argb: NAVY } };
  ws.addRow([]);
  for (const [k, v] of [["Empresa", t.name], ["Periodo", rng ? `${rng.desde} a ${rng.hasta}` : "Corte al momento de generar"], ["Moneda", t.currency], ["Generado", new Date().toISOString().replace("T", " ").slice(0, 19) + " UTC"], ["Generado por", user.name]]) {
    const r = ws.addRow([k, v]);
    r.getCell(1).font = { bold: true };
  }
}

export function quarterRange(year, q, tz) {
  const y = Number(year), qq = Math.min(4, Math.max(1, Number(q)));
  const desde = `${y}-${String((qq - 1) * 3 + 1).padStart(2, "0")}-01`;
  const endMonth = qq * 3;
  const last = new Date(Date.UTC(y, endMonth, 0)).getUTCDate();
  const hasta = `${y}-${String(endMonth).padStart(2, "0")}-${last}`;
  const toUtc = (day) => new Date(new Date(day + "T00:00:00Z").getTime() - Number(tz) * 60000).toISOString();
  const next = new Date(Date.UTC(y, endMonth, 1)).toISOString().slice(0, 10);
  return { desde, hasta, fromUtc: toUtc(desde), toUtc: toUtc(next) };
}

const txDetail = (t, rng, kind) => all(
  `SELECT t.ext_id, t.ts, t.kind, t.channel, t.method, t.amount, t.status, t.counterparty, t.reference, a.code AS acc_code, a.name AS acc_name
     FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id
    WHERE t.tenant_id = ? AND t.kind = ? AND t.ts >= ? AND t.ts < ? ORDER BY t.ts`,
  t.id, kind, rng.fromUtc, rng.toUtc,
);
const detailCols = [
  { h: "Id", k: "ext_id", w: 16 }, { h: "Fecha", k: "fecha", w: 18 }, { h: "Cuenta", k: "acc_code", w: 12 }, { h: "Titular", k: "acc_name", w: 28 },
  { h: "Canal", k: "channel", w: 14 }, { h: "Estado", k: "estado", w: 12 }, { h: "Monto", k: "amount", money: true, w: 16 },
  { h: "Contraparte", k: "counterparty", w: 24 }, { h: "Referencia", k: "reference", w: 16 },
];
const decorate = (rows, t) => rows.map((r) => ({ ...r, fecha: fmtDateTime(r.ts, t.tz), estado: STATUS_LABEL[r.status] ?? r.status, tipo: KIND_LABEL[r.kind] ?? r.kind }));

async function groupBy(t, rng, kind, col) {
  return all(
    `SELECT COALESCE(NULLIF(${col}, ''), 'Sin dato') AS k, COUNT(*) AS n, COALESCE(SUM(CASE WHEN status = 'aprobada' THEN amount END), 0) AS total
       FROM transactions WHERE tenant_id = ? AND kind = ? AND ts >= ? AND ts < ? GROUP BY k ORDER BY total DESC`,
    t.id, kind, rng.fromUtc, rng.toUtc,
  );
}

const BUILDERS = {
  async dispersiones(wb, t, rng) {
    sheet(wb, "Resumen por canal", [{ h: "Canal", k: "k", w: 20 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto aprobado", k: "total", money: true, w: 18 }], await groupBy(t, rng, "cash_out", "channel"), t);
    sheet(wb, "Resumen por estado", [{ h: "Estado", k: "k", w: 20 }, { h: "Movimientos", k: "n", int: true }], await groupBy(t, rng, "cash_out", "status"), t);
    sheet(wb, "Detalle", detailCols, decorate(await txDetail(t, rng, "cash_out"), t), t);
  },
  async recaudos(wb, t, rng) {
    sheet(wb, "Resumen por canal", [{ h: "Canal", k: "k", w: 20 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto aprobado", k: "total", money: true, w: 18 }], await groupBy(t, rng, "cash_in", "channel"), t);
    const byDay = await all(
      `SELECT ${localDay("ts", t.tz)} AS d, COUNT(*) AS n, COALESCE(SUM(CASE WHEN status = 'aprobada' THEN amount END), 0) AS total
         FROM transactions WHERE tenant_id = ? AND kind = 'cash_in' AND ts >= ? AND ts < ? GROUP BY d ORDER BY d`,
      t.id, rng.fromUtc, rng.toUtc,
    );
    sheet(wb, "Por día", [{ h: "Día", k: "d", w: 14 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto aprobado", k: "total", money: true, w: 18 }], byDay, t);
    sheet(wb, "Detalle", detailCols, decorate(await txDetail(t, rng, "cash_in"), t), t);
  },
  async regulatorio_trimestral(wb, t, rng) {
    const rows = await all(
      `SELECT substr(${localDay("ts", t.tz)}, 1, 7) AS mes, kind, COUNT(*) AS n, COALESCE(SUM(amount), 0) AS total, COUNT(DISTINCT account_id) AS cuentas
         FROM transactions WHERE tenant_id = ? AND status = 'aprobada' AND ts >= ? AND ts < ? GROUP BY mes, kind ORDER BY mes, kind`,
      t.id, rng.fromUtc, rng.toUtc,
    );
    sheet(wb, "Por mes y tipo", [{ h: "Mes", k: "mes", w: 10 }, { h: "Tipo", k: "tipo", w: 16 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto", k: "total", money: true, w: 18 }, { h: "Cuentas distintas", k: "cuentas", int: true }],
      rows.map((r) => ({ ...r, tipo: KIND_LABEL[r.kind] ?? r.kind })), t);
    const ch = await all(
      `SELECT kind, COALESCE(NULLIF(channel, ''), 'Sin dato') AS canal, COUNT(*) AS n, COALESCE(SUM(amount), 0) AS total
         FROM transactions WHERE tenant_id = ? AND status = 'aprobada' AND ts >= ? AND ts < ? GROUP BY kind, canal ORDER BY kind, total DESC`,
      t.id, rng.fromUtc, rng.toUtc,
    );
    sheet(wb, "Por canal", [{ h: "Tipo", k: "tipo", w: 16 }, { h: "Canal", k: "canal", w: 18 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto", k: "total", money: true, w: 18 }],
      ch.map((r) => ({ ...r, tipo: KIND_LABEL[r.kind] ?? r.kind })), t);
  },
  async facturacion_contable(wb, t, rng) {
    const rows = await all(
      `SELECT a.code, a.name, a.kind,
              COALESCE(SUM(CASE WHEN t.kind IN ('cash_in') OR (t.kind = 'ajuste' AND t.amount > 0) THEN ABS(t.amount) END), 0) AS creditos,
              COALESCE(SUM(CASE WHEN t.kind IN ('cash_out','compra','pago','transferencia') OR (t.kind = 'ajuste' AND t.amount < 0) THEN ABS(t.amount) END), 0) AS debitos,
              COUNT(*) AS n
         FROM transactions t JOIN accounts a ON a.id = t.account_id
        WHERE t.tenant_id = ? AND t.status = 'aprobada' AND t.ts >= ? AND t.ts < ? GROUP BY a.id ORDER BY a.code`,
      t.id, rng.fromUtc, rng.toUtc,
    );
    sheet(wb, "Por cuenta", [{ h: "Cuenta", k: "code", w: 12 }, { h: "Titular", k: "name", w: 30 }, { h: "Tipo de cuenta", k: "kind", w: 14 }, { h: "Movimientos", k: "n", int: true },
      { h: "Créditos", k: "creditos", money: true, w: 18 }, { h: "Débitos", k: "debitos", money: true, w: 18 }, { h: "Neto", k: "neto", money: true, w: 18 }],
      rows.map((r) => ({ ...r, neto: Number(r.creditos) - Number(r.debitos) })), t);
    const kinds = await all(
      `SELECT kind, COUNT(*) AS n, COALESCE(SUM(amount), 0) AS total FROM transactions WHERE tenant_id = ? AND status = 'aprobada' AND ts >= ? AND ts < ? GROUP BY kind ORDER BY total DESC`,
      t.id, rng.fromUtc, rng.toUtc,
    );
    sheet(wb, "Por tipo de movimiento", [{ h: "Tipo", k: "tipo", w: 18 }, { h: "Movimientos", k: "n", int: true }, { h: "Monto", k: "total", money: true, w: 18 }], kinds.map((r) => ({ ...r, tipo: KIND_LABEL[r.kind] ?? r.kind })), t);
  },
  async storage_facturacion(wb, t, rng) {
    const rows = await all(
      `SELECT a.code, a.name, s.warehouse, COUNT(*) AS dias, SUM(s.units) AS unidades_dia, ROUND(AVG(s.units)) AS promedio, SUM(s.units * s.rate) AS valor
         FROM storage_records s JOIN accounts a ON a.id = s.account_id
        WHERE s.tenant_id = ? AND s.day BETWEEN ? AND ? GROUP BY a.id, s.warehouse ORDER BY a.name, s.warehouse`,
      t.id, rng.desde, rng.hasta,
    );
    sheet(wb, "Por cliente y bodega", [{ h: "Cuenta", k: "code", w: 12 }, { h: "Cliente", k: "name", w: 30 }, { h: "Bodega", k: "warehouse", w: 16 }, { h: "Días registrados", k: "dias", int: true },
      { h: "Unidades-día", k: "unidades_dia", int: true, w: 16 }, { h: "Promedio diario", k: "promedio", int: true, w: 16 }, { h: "Valor a facturar", k: "valor", money: true, w: 18 }], rows, t);
    const det = await all(
      `SELECT s.day, a.code, a.name, s.warehouse, s.units, s.volume_m3, s.rate, s.units * s.rate AS valor, s.notes
         FROM storage_records s JOIN accounts a ON a.id = s.account_id WHERE s.tenant_id = ? AND s.day BETWEEN ? AND ? ORDER BY s.day, a.name`,
      t.id, rng.desde, rng.hasta,
    );
    sheet(wb, "Registro diario", [{ h: "Día", k: "day", w: 12 }, { h: "Cuenta", k: "code", w: 12 }, { h: "Cliente", k: "name", w: 28 }, { h: "Bodega", k: "warehouse", w: 14 },
      { h: "Unidades", k: "units", int: true }, { h: "Volumen m³", k: "volume_m3" }, { h: "Tarifa unidad-día", k: "rate", money: true, w: 16 }, { h: "Valor", k: "valor", money: true, w: 16 }, { h: "Notas", k: "notes", w: 24 }], det, t);
  },
  async facturacion_corporativa(wb, t, rng) {
    const rows = await all(
      `SELECT a.code, a.name,
              COALESCE((SELECT COUNT(*) FROM transactions x WHERE x.account_id = a.id AND x.status = 'aprobada' AND x.ts >= ? AND x.ts < ?), 0) AS movimientos,
              COALESCE((SELECT SUM(x.amount) FROM transactions x WHERE x.account_id = a.id AND x.status = 'aprobada' AND x.ts >= ? AND x.ts < ?), 0) AS monto,
              COALESCE((SELECT SUM(s.units * s.rate) FROM storage_records s WHERE s.account_id = a.id AND s.day BETWEEN ? AND ?), 0) AS almacenamiento
         FROM accounts a WHERE a.tenant_id = ? AND a.kind = 'corporativo' ORDER BY a.name`,
      rng.fromUtc, rng.toUtc, rng.fromUtc, rng.toUtc, rng.desde, rng.hasta, t.id,
    );
    sheet(wb, "Clientes corporativos", [{ h: "Cuenta", k: "code", w: 12 }, { h: "Cliente", k: "name", w: 32 }, { h: "Movimientos", k: "movimientos", int: true },
      { h: "Monto movido", k: "monto", money: true, w: 18 }, { h: "Almacenamiento", k: "almacenamiento", money: true, w: 18 }], rows, t);
  },
  async saldos_billetera(wb, t) {
    const rows = await all("SELECT code, name, kind, balance, threshold, blocked FROM accounts WHERE tenant_id = ? ORDER BY kind, code", t.id);
    sheet(wb, "Saldos", [{ h: "Cuenta", k: "code", w: 12 }, { h: "Titular", k: "name", w: 32 }, { h: "Tipo", k: "kind", w: 14 }, { h: "Saldo", k: "balance", money: true, w: 18 },
      { h: "Umbral propio", k: "threshold", money: true, w: 16 }, { h: "Bloqueada", k: "bloq", w: 11 }], rows.map((r) => ({ ...r, bloq: r.blocked ? "Sí" : "No" })), t);
    const kinds = await all("SELECT kind, COUNT(*) AS n, SUM(balance) AS total FROM accounts WHERE tenant_id = ? GROUP BY kind ORDER BY total DESC", t.id);
    sheet(wb, "Resumen", [{ h: "Tipo de cuenta", k: "kind", w: 18 }, { h: "Cuentas", k: "n", int: true }, { h: "Saldo total", k: "total", money: true, w: 20 }], kinds, t);
  },
  async alertas(wb, t, rng) {
    const rows = await all(
      `SELECT x.created_at, x.rule, x.severity, x.status, x.amount, x.detail, x.resolution, x.assigned, a.code, a.name
         FROM alerts x LEFT JOIN accounts a ON a.id = x.account_id
        WHERE x.tenant_id = ? AND x.created_at >= ? AND x.created_at < ? ORDER BY x.created_at`,
      t.id, rng.fromUtc.replace("T", " ").slice(0, 19), rng.toUtc.replace("T", " ").slice(0, 19),
    );
    sheet(wb, "Alertas", [{ h: "Creada (UTC)", k: "created_at", w: 20 }, { h: "Regla", k: "regla", w: 28 }, { h: "Severidad", k: "severity", w: 11 }, { h: "Estado", k: "status", w: 13 },
      { h: "Cuenta", k: "code", w: 12 }, { h: "Titular", k: "name", w: 26 }, { h: "Monto", k: "amount", money: true, w: 16 }, { h: "Detalle", k: "detail", w: 40 }, { h: "Resolución", k: "resolution", w: 30 }, { h: "Revisó", k: "assigned", w: 16 }],
      rows.map((r) => ({ ...r, regla: RULE_BY_ID[r.rule]?.name ?? r.rule, severity: SEV_LABEL[r.severity] ?? r.severity, status: ALERT_LABEL[r.status] ?? r.status })), t);
  },
};

export async function buildReport(id, t, rng, user) {
  const report = REPORTS[id];
  if (!report || !BUILDERS[id]) throw new Error("Informe no encontrado.");
  const wb = new ExcelJS.Workbook();
  wb.creator = "FluxGuard";
  wb.created = new Date();
  cover(wb, t, report, report.period === "corte" ? null : rng, user);
  await BUILDERS[id](wb, t, rng);
  return { buffer: Buffer.from(await wb.xlsx.writeBuffer()), filename: `FluxGuard_${id}_${report.period === "corte" ? new Date().toISOString().slice(0, 10) : `${rng.desde}_${rng.hasta}`}.xlsx` };
}
