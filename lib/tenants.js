// Empresas (clientes de FluxGuard) y sus ajustes.
import { all, one, run } from "./db.js";

export const slugify = (s) =>
  String(s ?? "").toLowerCase().normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 40);

export async function tenantById(id) {
  const t = await one("SELECT * FROM tenants WHERE id = ?", id);
  if (!t) return null;
  let settings = {};
  try { settings = JSON.parse(t.settings || "{}"); } catch {}
  return { ...t, tz: t.tz_offset, settings };
}

export const listTenants = () =>
  all(`SELECT t.*, (SELECT COUNT(*) FROM users u WHERE u.tenant_id = t.id) AS usuarios,
              (SELECT COUNT(*) FROM transactions x WHERE x.tenant_id = t.id) AS movimientos
         FROM tenants t ORDER BY t.created_at DESC`);

export async function createTenant({ name, currency = "COP", decimals = 0, tz = -300 }) {
  const base = slugify(name) || "empresa";
  let slug = base;
  for (let i = 2; await one("SELECT 1 FROM tenants WHERE slug = ?", slug); i++) slug = `${base}-${i}`;
  const r = await run("INSERT INTO tenants (slug, name, currency, decimals, tz_offset) VALUES (?, ?, ?, ?, ?)", slug, name, currency, decimals, tz);
  return r.lastInsertRowid;
}

export async function updateSettings(tid, patch) {
  const t = await tenantById(tid);
  const next = { ...t.settings, ...patch };
  await run("UPDATE tenants SET settings = ? WHERE id = ?", JSON.stringify(next), tid);
  return next;
}

/** Borra todos los datos operativos de una empresa (no toca usuarios ni ajustes). */
export async function clearTenantData(tid) {
  for (const t of ["alerts", "blocks", "storage_records", "transactions", "accounts"]) await run(`DELETE FROM ${t} WHERE tenant_id = ?`, tid);
}
