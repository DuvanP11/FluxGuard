"use server";
// Administración de la empresa: usuarios, llaves de API, cargas CSV, reglas, seguridad y datos de la empresa.
// Todo exige rol admin (o plataforma en /plataforma) y opera solo sobre la empresa del usuario.
import { revalidatePath } from "next/cache";
import { headers } from "next/headers";
import { randomBytes } from "node:crypto";
import { requireAction, hashPassword } from "@/lib/auth";
import { one, run } from "@/lib/db";
import { TENANT_ROLES } from "@/lib/access";
import { logEvent, blockIp, unblockIp, clientIp } from "@/lib/security";
import { sha256 } from "@/lib/session";
import { parseCsv } from "@/lib/csv";
import { ingestAccounts, ingestTransactions } from "@/lib/ingest";
import { tenantById, updateSettings, clearTenantData } from "@/lib/tenants";
import { DEFAULTS, PARAM_LABEL, RULES, runRules } from "@/lib/rules";
import { parseMoney } from "@/lib/format";
import { seedDemo } from "@/lib/demo";

const wrap = (fn) => async (...a) => { try { return await fn(...a); } catch (e) { return { error: e.message }; } };
const audit = async (u, kind, detail) =>
  logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind, detail, ip: clientIp(await headers()) });
const tempPassword = async () => "Fg" + randomBytes(9).toString("base64url").replace(/[^a-zA-Z0-9]/g, "x") + "7";

// ── Usuarios ──
export const createUserAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const username = String(form.get("username") ?? "").trim().toLowerCase();
  const name = String(form.get("name") ?? "").trim().slice(0, 120);
  const email = String(form.get("email") ?? "").trim().slice(0, 160);
  const role = String(form.get("role") ?? "");
  if (!/^[a-z0-9._-]{3,40}$/.test(username)) return { error: "Usuario: 3 a 40 caracteres (letras, números, punto, guion)." };
  if (!name) return { error: "Escribe el nombre." };
  if (!TENANT_ROLES.includes(role)) return { error: "Rol no válido." };
  if (email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) return { error: "Correo no válido." };
  if (await one("SELECT 1 FROM users WHERE username = ?", username)) return { error: "Ese usuario ya existe." };
  const pass = await tempPassword();
  await run("INSERT INTO users (tenant_id, username, name, email, role, pass_hash, must_change) VALUES (?, ?, ?, ?, ?, ?, 1)",
    u.tid, username, name, email, role, await hashPassword(pass));
  await audit(u, "usuario_creado", `${username} (${role})`);
  revalidatePath("/admin/usuarios");
  return { ok: `Usuario ${username} creado. Entrégale esta contraseña temporal; la cambiará al entrar.`, secret: pass };
});

async function ownUser(u, id) {
  const target = await one("SELECT id, username, role FROM users WHERE id = ? AND tenant_id = ?", Number(id), u.tid);
  if (!target) throw new Error("Usuario no encontrado.");
  return target;
}

export const setUserActiveAction = wrap(async (id, active) => {
  const u = await requireAction("admin");
  const t = await ownUser(u, id);
  if (t.id === u.id) return { error: "No puedes desactivar tu propio usuario." };
  await run("UPDATE users SET active = ? WHERE id = ?", active ? 1 : 0, t.id);
  if (!active) await run("DELETE FROM sessions WHERE user_id = ?", t.id);
  await audit(u, active ? "usuario_activado" : "usuario_desactivado", t.username);
  revalidatePath("/admin/usuarios");
  return { ok: true };
});

export const setUserRoleAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const t = await ownUser(u, form.get("id"));
  const role = String(form.get("role") ?? "");
  if (!TENANT_ROLES.includes(role)) return { error: "Rol no válido." };
  if (t.id === u.id && role !== "admin") return { error: "No puedes quitarte el rol de administrador." };
  await run("UPDATE users SET role = ? WHERE id = ?", role, t.id);
  await run("DELETE FROM sessions WHERE user_id = ? AND user_id != ?", t.id, u.id);
  await audit(u, "rol_cambiado", `${t.username} → ${role}`);
  revalidatePath("/admin/usuarios");
  return { ok: `Rol de ${t.username} actualizado.` };
});

export const resetPasswordAction = wrap(async (id) => {
  const u = await requireAction("admin");
  const t = await ownUser(u, id);
  const pass = await tempPassword();
  await run("UPDATE users SET pass_hash = ?, must_change = 1, locked_until = 0 WHERE id = ?", await hashPassword(pass), t.id);
  await run("DELETE FROM sessions WHERE user_id = ?", t.id);
  await audit(u, "password_restablecida", t.username);
  return { ok: true, secret: pass, username: t.username };
});

// ── Llaves de API para la integración (/api/ingest) ──
export const createApiKeyAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const name = String(form.get("name") ?? "").trim().slice(0, 80);
  if (!name) return { error: "Ponle un nombre a la llave (por ejemplo, el sistema que la usará)." };
  const n = await one("SELECT COUNT(*) AS n FROM api_keys WHERE tenant_id = ? AND active = 1", u.tid);
  if (Number(n.n) >= 10) return { error: "Máximo 10 llaves activas." };
  const key = "fg_" + randomBytes(24).toString("base64url");
  await run("INSERT INTO api_keys (tenant_id, name, prefix, key_hash, created_by) VALUES (?, ?, ?, ?, ?)",
    u.tid, name, key.slice(0, 9), await sha256(key), u.name);
  await audit(u, "api_key_creada", name);
  revalidatePath("/admin/datos");
  return { ok: `Llave "${name}" creada.`, secret: key };
});

export const revokeApiKeyAction = wrap(async (id) => {
  const u = await requireAction("admin");
  const r = await one("SELECT name FROM api_keys WHERE id = ? AND tenant_id = ?", Number(id), u.tid);
  if (!r) return { error: "Llave no encontrada." };
  await run("UPDATE api_keys SET active = 0 WHERE id = ? AND tenant_id = ?", Number(id), u.tid);
  await audit(u, "api_key_revocada", r.name);
  revalidatePath("/admin/datos");
  return { ok: true };
});

// ── Cargas CSV ──
export const uploadCsvAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const kind = String(form.get("kind") ?? "");
  const file = form.get("file");
  if (!file || typeof file === "string" || !file.size) return { error: "Elige un archivo CSV." };
  if (file.size > 4 * 1024 * 1024) return { error: "El archivo pesa más de 4 MB. Divídelo en partes." };
  const text = (await file.text()).replace(/^\uFEFF/, "");
  const rows = parseCsv(text);
  if (!rows.length) return { error: "El archivo no tiene filas de datos." };
  const t = await tenantById(u.tid);
  const r = kind === "cuentas" ? await ingestAccounts(t, rows) : kind === "movimientos" ? await ingestTransactions(t, rows) : null;
  if (!r) return { error: "Tipo de carga no válido." };
  await audit(u, "carga_csv", `${kind}: ${r.ok} filas, ${r.errorCount} errores`);
  revalidatePath("/", "layout");
  const msg = `${r.ok.toLocaleString("es-CO")} filas cargadas · ${r.alertas.toLocaleString("es-CO")} alertas nuevas`;
  return r.errorCount ? { error: `${msg}. ${r.errorCount} filas con error: ${r.errors.slice(0, 8).join(" · ")}${r.errorCount > 8 ? " …" : ""}` } : { ok: msg };
});

export const seedDemoAction = wrap(async () => {
  const u = await requireAction("admin");
  const t = await tenantById(u.tid);
  const r = await seedDemo(t);
  await audit(u, "demo_cargada", JSON.stringify(r));
  revalidatePath("/", "layout");
  return { ok: true };
});

export const clearDataAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const t = await tenantById(u.tid);
  if (String(form.get("confirm") ?? "").trim() !== t.name) return { error: `Escribe exactamente "${t.name}" para confirmar.` };
  await clearTenantData(u.tid);
  await audit(u, "datos_borrados", t.name);
  revalidatePath("/", "layout");
  return { ok: "Se borraron cuentas, movimientos, storage, alertas y bloqueos." };
});

// ── Reglas ──
export const saveRulesAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const t = await tenantById(u.tid);
  const reglas = {};
  for (const [k, [, type]] of Object.entries(PARAM_LABEL)) {
    const raw = String(form.get(k) ?? "").trim();
    if (!raw) continue;
    const v = type === "money" ? parseMoney(raw, t.decimals) : Number.parseInt(raw, 10);
    if (v == null || !Number.isFinite(v) || v < 0) return { error: `Valor no válido en "${PARAM_LABEL[k][0]}".` };
    if (["horario_desde", "horario_hasta"].includes(k) && v > 23) return { error: "Las horas van de 0 a 23." };
    if (k === "fraccion_pct" && (v < 1 || v > 99)) return { error: "El porcentaje va de 1 a 99." };
    if (v !== DEFAULTS[k]) reglas[k] = v;
  }
  const off = RULES.filter((r) => form.get(`on_${r.id}`) !== "1").map((r) => r.id);
  await updateSettings(u.tid, { reglas, reglas_off: off });
  const nuevas = await runRules(await tenantById(u.tid), new Date(Date.now() - 90 * 86400000).toISOString());
  await audit(u, "reglas_actualizadas", `${Object.keys(reglas).length} ajustes, ${off.length} apagadas`);
  revalidatePath("/", "layout");
  return { ok: `Reglas guardadas. Se revisaron los últimos 90 días: ${nuevas.toLocaleString("es-CO")} alertas nuevas.` };
});

// ── Seguridad ──
export const blockIpAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const ip = String(form.get("ip") ?? "").trim();
  if (!/^[0-9a-fA-F:.]{3,45}$/.test(ip)) return { error: "IP no válida." };
  if (ip === clientIp(await headers())) return { error: "Esa es tu propia IP: te quedarías por fuera." };
  const hours = Number(form.get("hours") || 0);
  await blockIp(ip, hours > 0 ? Math.min(hours, 24 * 365) : 0, String(form.get("reason") ?? "").slice(0, 200), u.username, u.tid);
  await audit(u, "ip_bloqueada_manual", ip);
  revalidatePath("/admin/seguridad");
  return { ok: `IP ${ip} bloqueada.` };
});

export const unblockIpAction = wrap(async (ip) => {
  const u = await requireAction("admin");
  await unblockIp(String(ip), u.tid);
  await audit(u, "ip_desbloqueada", String(ip));
  revalidatePath("/admin/seguridad");
  return { ok: true };
});

export const closeSessionAction = wrap(async (idHash) => {
  const u = await requireAction("admin");
  const s = await one("SELECT s.id_hash, u.username FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.id_hash = ? AND s.tenant_id = ?", String(idHash), u.tid);
  if (!s) return { error: "Sesión no encontrada." };
  await run("DELETE FROM sessions WHERE id_hash = ?", s.id_hash);
  await audit(u, "sesion_cerrada_admin", s.username);
  revalidatePath("/admin/seguridad");
  return { ok: true };
});

// ── Empresa ──
export const saveTenantAction = wrap(async (_p, form) => {
  const u = await requireAction("admin");
  const name = String(form.get("name") ?? "").trim().slice(0, 120);
  const tz = Number.parseInt(String(form.get("tz") ?? "-300"), 10);
  if (!name) return { error: "Escribe el nombre de la empresa." };
  if (!Number.isFinite(tz) || tz < -720 || tz > 840) return { error: "Zona horaria no válida." };
  await run("UPDATE tenants SET name = ?, tz_offset = ? WHERE id = ?", name, tz, u.tid);
  await audit(u, "empresa_actualizada", name);
  revalidatePath("/", "layout");
  return { ok: "Datos de la empresa guardados." };
});

