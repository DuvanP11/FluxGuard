"use server";
// Plataforma (Fluxa): alta de empresas cliente, su primer administrador, activar/desactivar y demo.
import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { headers } from "next/headers";
import { randomBytes } from "node:crypto";
import { requireAction, hashPassword, currentUser } from "@/lib/auth";
import { one, run } from "@/lib/db";
import { createTenant, tenantById } from "@/lib/tenants";
import { seedDemo } from "@/lib/demo";
import { logEvent, clientIp, blockIp, unblockIp } from "@/lib/security";

const CURRENCIES = { COP: 0, USD: 2, MXN: 2, PEN: 2, CLP: 0, EUR: 2 };
const wrap = (fn) => async (...a) => { try { return await fn(...a); } catch (e) { return { error: e.message }; } };
const audit = async (u, kind, detail) => logEvent({ userId: u.id, username: u.username, kind, detail, ip: clientIp(await headers()) });

export const createTenantAction = wrap(async (_p, form) => {
  const u = await requireAction("plataforma");
  const name = String(form.get("name") ?? "").trim().slice(0, 120);
  const currency = String(form.get("currency") ?? "COP");
  const tz = Number.parseInt(String(form.get("tz") ?? "-300"), 10);
  const username = String(form.get("admin_user") ?? "").trim().toLowerCase();
  const adminName = String(form.get("admin_name") ?? "").trim().slice(0, 120);
  if (!name) return { error: "Escribe el nombre de la empresa." };
  if (!(currency in CURRENCIES)) return { error: "Moneda no válida." };
  if (!/^[a-z0-9._-]{3,40}$/.test(username)) return { error: "Usuario administrador: 3 a 40 caracteres (letras, números, punto, guion)." };
  if (await one("SELECT 1 FROM users WHERE username = ?", username)) return { error: "Ese usuario ya existe." };
  const tid = await createTenant({ name, currency, decimals: CURRENCIES[currency], tz: Number.isFinite(tz) ? tz : -300 });
  const pass = "Fg" + randomBytes(9).toString("base64url").replace(/[^a-zA-Z0-9]/g, "x") + "7";
  await run("INSERT INTO users (tenant_id, username, name, role, pass_hash, must_change) VALUES (?, ?, ?, 'admin', ?, 1)",
    Number(tid), username, adminName || `Administrador ${name}`, await hashPassword(pass));
  if (form.get("demo") === "1") await seedDemo(await tenantById(Number(tid)));
  await audit(u, "empresa_creada", `${name} · admin ${username}`);
  revalidatePath("/plataforma");
  return { ok: `Empresa "${name}" creada. Usuario administrador: ${username}. Contraseña temporal:`, secret: pass };
});

export const setTenantActiveAction = wrap(async (id, active) => {
  const u = await requireAction("plataforma");
  const t = await tenantById(Number(id));
  if (!t) return { error: "Empresa no encontrada." };
  await run("UPDATE tenants SET active = ? WHERE id = ?", active ? 1 : 0, t.id);
  if (!active) await run("DELETE FROM sessions WHERE tenant_id = ?", t.id);
  await audit(u, active ? "empresa_activada" : "empresa_desactivada", t.name);
  revalidatePath("/plataforma");
  return { ok: true };
});

export const seedTenantDemoAction = wrap(async (id) => {
  const u = await requireAction("plataforma");
  const t = await tenantById(Number(id));
  if (!t) return { error: "Empresa no encontrada." };
  await seedDemo(t);
  await audit(u, "demo_cargada", t.name);
  revalidatePath("/plataforma");
  return { ok: true };
});

export const globalBlockIpAction = wrap(async (_p, form) => {
  const u = await requireAction("plataforma");
  const ip = String(form.get("ip") ?? "").trim();
  if (!/^[0-9a-fA-F:.]{3,45}$/.test(ip)) return { error: "IP no válida." };
  if (ip === clientIp(await headers())) return { error: "Esa es tu propia IP." };
  const hours = Number(form.get("hours") || 0);
  await blockIp(ip, hours > 0 ? Math.min(hours, 24 * 365) : 0, String(form.get("reason") ?? "").slice(0, 200), u.username, 0);
  await audit(u, "ip_bloqueada_manual", `${ip} (global)`);
  revalidatePath("/plataforma");
  return { ok: `IP ${ip} bloqueada en toda la plataforma.` };
});

export const globalUnblockIpAction = wrap(async (ip) => {
  const u = await requireAction("plataforma");
  await unblockIp(String(ip), 0);
  await audit(u, "ip_desbloqueada", `${ip} (global)`);
  revalidatePath("/plataforma");
  return { ok: true };
});

/** Plataforma entra al portal de una empresa (para revisarla o mostrar la demo) y luego vuelve. */
export async function enterTenantAction(id) {
  const u = await currentUser();
  if (!u || u.realRole !== "plataforma") return { error: "Solo Plataforma puede entrar a una empresa." };
  const t = await tenantById(Number(id));
  if (!t) return { error: "Empresa no encontrada." };
  await run("UPDATE sessions SET view_tenant_id = ? WHERE id_hash = ?", t.id, u.sessionHash);
  await logEvent({ tenantId: t.id, userId: u.id, username: u.username, kind: "plataforma_entra", detail: t.name, ip: clientIp(await headers()) });
  redirect("/");
}

export async function exitTenantAction() {
  const u = await currentUser();
  if (!u || u.realRole !== "plataforma") redirect("/");
  await run("UPDATE sessions SET view_tenant_id = NULL WHERE id_hash = ?", u.sessionHash);
  if (u.viewing) await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "plataforma_sale", detail: u.tenant?.name, ip: clientIp(await headers()) });
  redirect("/plataforma");
}
