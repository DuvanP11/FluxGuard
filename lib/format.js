// Formatos y rangos de fecha. Los montos se guardan en unidades mínimas (tenants.decimals) y las fechas en UTC;
// se muestran y agrupan en la hora local de cada empresa (tenants.tz_offset, en minutos; Colombia = -300).

export function money(amount, t, { compact = false } = {}) {
  const dec = Number(t?.decimals ?? 0);
  const v = Number(amount ?? 0) / 10 ** dec;
  try {
    return new Intl.NumberFormat("es-CO", {
      style: "currency", currency: t?.currency || "COP",
      maximumFractionDigits: compact ? 1 : dec, minimumFractionDigits: compact ? 0 : dec,
      notation: compact ? "compact" : "standard",
    }).format(v);
  } catch {
    return v.toLocaleString("es-CO");
  }
}
export const num = (n) => Number(n ?? 0).toLocaleString("es-CO");
export const pct = (a, b) => (b ? `${((100 * a) / b).toLocaleString("es-CO", { maximumFractionDigits: 1 })} %` : "—");

/** Convierte un monto escrito por una persona ("1.250.000" o "1250000,50") a unidades mínimas. */
export function parseMoney(text, decimals = 0) {
  const s = String(text ?? "").trim().replace(/[^\d.,-]/g, "");
  if (!s) return null;
  const neg = s.startsWith("-");
  let intPart = s.replace(/-/g, ""), frac = "";
  // El último separador es decimal solo si la moneda usa decimales y le siguen 1 o 2 dígitos al final.
  const m = decimals > 0 ? intPart.match(/^(.*)[.,](\d{1,2})$/) : null;
  if (m) { intPart = m[1]; frac = m[2]; }
  intPart = intPart.replace(/[.,]/g, "");
  if (!/^\d+$/.test(intPart)) return null;
  const v = Number(intPart) * 10 ** decimals + Number((frac + "00").slice(0, decimals) || 0);
  return neg ? -v : v;
}

/** Expresión SQL del día local de una columna ISO-UTC. */
export const localDay = (col, tz) => `date(${col}, '${Number(tz) >= 0 ? "+" : ""}${Number(tz)} minutes')`;
export const localHour = (col, tz) => `CAST(strftime('%H', ${col}, '${Number(tz) >= 0 ? "+" : ""}${Number(tz)} minutes') AS INTEGER)`;

const isDay = (s) => /^\d{4}-\d{2}-\d{2}$/.test(String(s ?? ""));
export function todayLocal(tz = -300) {
  return new Date(Date.now() + Number(tz) * 60000).toISOString().slice(0, 10);
}
export function addDays(day, n) {
  const d = new Date(day + "T00:00:00Z");
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

/** Rango [desde, hasta] (días locales, inclusive) desde los parámetros de la URL. Por defecto los últimos 30 días.
 *  Devuelve también los límites en UTC para filtrar la columna ts. */
export function range(sp, tz = -300, defDays = 30) {
  const hoy = todayLocal(tz);
  let hasta = isDay(sp?.hasta) ? sp.hasta : hoy;
  let desde = isDay(sp?.desde) ? sp.desde : addDays(hasta, -(defDays - 1));
  if (desde > hasta) [desde, hasta] = [hasta, desde];
  // Máximo 400 días por consulta.
  if (addDays(desde, 400) < hasta) desde = addDays(hasta, -400);
  const toUtc = (day) => new Date(new Date(day + "T00:00:00Z").getTime() - Number(tz) * 60000).toISOString();
  return { desde, hasta, fromUtc: toUtc(desde), toUtc: toUtc(addDays(hasta, 1)) };
}

/** Lista de días entre desde y hasta (para rellenar huecos en las series). */
export function daysBetween(desde, hasta) {
  const out = [];
  for (let d = desde; d <= hasta && out.length < 401; d = addDays(d, 1)) out.push(d);
  return out;
}

export function fmtDateTime(iso, tz = -300) {
  if (!iso) return "";
  const d = new Date(new Date(iso).getTime() + Number(tz) * 60000).toISOString();
  return `${d.slice(0, 10)} ${d.slice(11, 16)}`;
}
export const fmtDay = (day) => {
  const [y, m, d] = String(day).split("-");
  return `${d}/${m}/${y}`;
};

export const KIND_LABEL = {
  cash_in: "Cash in", cash_out: "Cash out", compra: "Compra", pago: "Pago", ajuste: "Ajuste", transferencia: "Transferencia",
};
export const STATUS_LABEL = { aprobada: "Aprobada", pendiente: "Pendiente", rechazada: "Rechazada", reversada: "Reversada" };
