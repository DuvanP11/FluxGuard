// Autenticación en el servidor (Node): contraseñas con scrypt, sesiones guardadas como hash y revocables,
// y el guardián de cada página/acción: requireUser("modulo"). Nunca confiar en lo que muestra el menú.
import "server-only";
import { scrypt, randomBytes, timingSafeEqual } from "node:crypto";
import { promisify } from "node:util";
import { cookies, headers } from "next/headers";
import { redirect } from "next/navigation";
import { one, run } from "./db.js";
import { can } from "./access.js";
import { COOKIE, SESSION_HOURS, newSessionToken, readSessionCookie, sha256, sessionCookieHeader } from "./session.js";
import { clientIp, ipBlocked, loginAllowed, logEvent, recordLogin } from "./security.js";

const scryptAsync = promisify(scrypt);
const now = () => Math.floor(Date.now() / 1000);
const IDLE_SECONDS = 2 * 3600; // sin actividad por 2 horas, la sesión se cierra

export async function hashPassword(pw) {
  const salt = randomBytes(16);
  const key = await scryptAsync(String(pw), salt, 64, { N: 16384, r: 8, p: 1 });
  return `scrypt$${salt.toString("base64")}$${key.toString("base64")}`;
}
export async function verifyPassword(pw, stored) {
  const [alg, s, k] = String(stored ?? "").split("$");
  if (alg !== "scrypt" || !s || !k) return false;
  const key = await scryptAsync(String(pw), Buffer.from(s, "base64"), 64, { N: 16384, r: 8, p: 1 });
  const expected = Buffer.from(k, "base64");
  return expected.length === key.length && timingSafeEqual(expected, key);
}
// Hash de una contraseña que no existe: si el usuario no existe igual se gasta el mismo tiempo.
let dummyHash;
const getDummy = async () => (dummyHash ??= await hashPassword("no-existe-" + randomBytes(8).toString("hex")));

/** Intenta iniciar sesión. Devuelve { ok, error?, cookie?, maxAge? }. */
export async function login(usernameRaw, password, h) {
  const username = String(usernameRaw ?? "").trim().toLowerCase().slice(0, 80);
  const ip = clientIp(h);
  const agent = (h.get("user-agent") || "").slice(0, 200);
  const generic = "Usuario o contraseña incorrectos.";

  if (await ipBlocked(ip)) {
    await logEvent({ kind: "ip_bloqueada", ip, username });
    return { ok: false, error: "Acceso bloqueado desde esta conexión." };
  }
  const allowed = await loginAllowed(ip, username);
  if (!allowed.ok) {
    await logEvent({ kind: "login_limitado", ip, username, detail: allowed.why });
    return { ok: false, error: "Demasiados intentos. Espera unos minutos e inténtalo de nuevo." };
  }
  const u = await one("SELECT * FROM users WHERE username = ?", username);
  const passOk = await verifyPassword(password, u?.pass_hash ?? (await getDummy()));
  if (!u || !passOk || !u.active) {
    const { locked } = await recordLogin(ip, username, false);
    await logEvent({ tenantId: u?.tenant_id ?? null, userId: u?.id ?? null, username, kind: locked ? "cuenta_bloqueada" : "login_fallido", ip });
    return { ok: false, error: generic };
  }
  if (Number(u.locked_until) > now()) {
    await logEvent({ tenantId: u.tenant_id, userId: u.id, username, kind: "login_cuenta_bloqueada", ip });
    return { ok: false, error: "La cuenta está bloqueada temporalmente por intentos fallidos. Intenta más tarde." };
  }
  if (u.tenant_id && (await ipBlocked(ip, u.tenant_id))) {
    await logEvent({ tenantId: u.tenant_id, userId: u.id, kind: "ip_bloqueada", ip, username });
    return { ok: false, error: "Acceso bloqueado desde esta conexión." };
  }
  if (u.tenant_id) {
    const t = await one("SELECT active FROM tenants WHERE id = ?", u.tenant_id);
    if (!t?.active) return { ok: false, error: "La empresa de esta cuenta está desactivada." };
  }
  await recordLogin(ip, username, true);
  const { raw, cookie } = await newSessionToken();
  const maxAge = SESSION_HOURS * 3600;
  await run(
    "INSERT INTO sessions (id_hash, user_id, tenant_id, ip, agent, expires_at, last_seen) VALUES (?, ?, ?, ?, ?, ?, ?)",
    await sha256(raw), u.id, u.tenant_id, ip, agent, now() + maxAge, now(),
  );
  await run("UPDATE users SET last_login = datetime('now'), locked_until = 0 WHERE id = ?", u.id);
  await logEvent({ tenantId: u.tenant_id, userId: u.id, username, kind: "login_ok", ip });
  return { ok: true, cookie: sessionCookieHeader(cookie, maxAge), mustChange: !!u.must_change };
}

/** Usuario de la sesión actual (o null). Revisa firma, hash en la base, vencimiento, inactividad e IP bloqueada. */
export async function currentUser() {
  const jar = await cookies();
  const raw = await readSessionCookie(jar.get(COOKIE)?.value);
  if (!raw) return null;
  const idHash = await sha256(raw);
  const s = await one(
    `SELECT s.id_hash, s.expires_at, s.last_seen, s.ip, s.view_tenant_id, u.id, u.tenant_id, u.username, u.name, u.role, u.active, u.must_change,
            t.name AS tenant_name, t.currency, t.decimals, t.tz_offset, t.settings, t.active AS tenant_active
       FROM sessions s JOIN users u ON u.id = s.user_id LEFT JOIN tenants t ON t.id = u.tenant_id
      WHERE s.id_hash = ?`,
    idHash,
  );
  if (!s || !s.active || s.expires_at < now() || s.last_seen + IDLE_SECONDS < now() || (s.tenant_id && !s.tenant_active)) {
    if (s) await run("DELETE FROM sessions WHERE id_hash = ?", idHash);
    return null;
  }
  const h = await headers();
  if (await ipBlocked(clientIp(h), s.tenant_id)) return null;
  // Actividad: se anota como mucho cada 5 minutos (menos escrituras).
  if (now() - s.last_seen > 300) await run("UPDATE sessions SET last_seen = ? WHERE id_hash = ?", now(), idHash);
  // Plataforma "dentro" de una empresa: ve y opera su portal como administrador (queda en el registro con su usuario).
  if (s.role === "plataforma" && s.view_tenant_id) {
    const t = await one("SELECT id, name, currency, decimals, tz_offset, settings FROM tenants WHERE id = ?", s.view_tenant_id);
    if (t) {
      let ts = {};
      try { ts = JSON.parse(t.settings || "{}"); } catch {}
      return {
        id: s.id, tid: t.id, username: s.username, name: s.name, role: "admin", realRole: "plataforma", viewing: true,
        mustChange: !!s.must_change, sessionHash: idHash,
        tenant: { id: t.id, name: t.name, currency: t.currency, decimals: t.decimals, tz: t.tz_offset, settings: ts },
      };
    }
  }
  let settings = {};
  try { settings = JSON.parse(s.settings || "{}"); } catch {}
  return {
    id: s.id, tid: s.tenant_id, username: s.username, name: s.name, role: s.role, realRole: s.role, viewing: false, mustChange: !!s.must_change,
    sessionHash: idHash,
    tenant: s.tenant_id ? { id: s.tenant_id, name: s.tenant_name, currency: s.currency, decimals: s.decimals, tz: s.tz_offset, settings } : null,
  };
}

/** Guardián de páginas: sin sesión → /login; sin permiso → Inicio. Devuelve el usuario. */
export async function requireUser(mod = null, action = "ver") {
  const u = await currentUser();
  if (!u) redirect("/login");
  if (u.mustChange) redirect("/cuenta?cambiar=1");
  if (mod && !can(u.role, mod, action)) redirect("/?sin-permiso=1");
  return u;
}

/** Guardián de acciones (server actions / API): lanza error en vez de redirigir. */
export async function requireAction(mod, action = "edit") {
  const u = await currentUser();
  if (!u) throw new Error("Tu sesión terminó. Vuelve a iniciar sesión.");
  if (mod && !can(u.role, mod, action)) {
    await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "permiso_denegado", detail: `${mod}:${action}` });
    throw new Error("No tienes permiso para esta acción.");
  }
  return u;
}

export async function logout() {
  const jar = await cookies();
  const raw = await readSessionCookie(jar.get(COOKIE)?.value);
  if (raw) {
    const idHash = await sha256(raw);
    const s = await one("SELECT s.user_id, s.tenant_id, u.username FROM sessions s JOIN users u ON u.id = s.user_id WHERE id_hash = ?", idHash);
    await run("DELETE FROM sessions WHERE id_hash = ?", idHash);
    if (s) await logEvent({ tenantId: s.tenant_id, userId: s.user_id, username: s.username, kind: "logout", ip: clientIp(await headers()) });
  }
  jar.delete(COOKIE);
}
