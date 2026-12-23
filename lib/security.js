// Seguridad de FluxGuard (mismos parches que el sitio de Fluxa): registro de eventos, bloqueo de IPs,
// límites de intentos de ingreso por usuario+IP, por IP y por usuario. Todo en la base: en Vercel cada
// petición puede caer en una instancia distinta, así que nada de esto puede vivir en memoria.
import { all, one, run } from "./db.js";

const now = () => Math.floor(Date.now() / 1000);

/** IP del cliente. En Vercel, x-forwarded-for la escribe la plataforma (el cliente no la puede falsear). */
export function clientIp(headers) {
  const h = (k) => headers.get(k) || "";
  const ip = (h("x-vercel-forwarded-for") || h("x-forwarded-for") || h("x-real-ip")).split(",")[0].trim();
  return ip || "127.0.0.1";
}

export async function logEvent({ tenantId = null, userId = null, username = null, kind, ip = null, detail = null }) {
  try {
    await run(
      "INSERT INTO security_events (tenant_id, user_id, username, kind, ip, detail, at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      tenantId, userId, username, kind, ip, detail ? String(detail).slice(0, 500) : null, now(),
    );
    // También a los logs de Vercel, con prefijo fácil de filtrar. Nunca contraseñas ni tokens.
    console.info(`SECURITY ${kind} tenant=${tenantId ?? "-"} user=${username ?? "-"} ip=${ip ?? "-"}`);
  } catch (e) {
    console.error("SECURITY no se pudo registrar el evento", kind, e?.message);
  }
}

/** ¿La IP está bloqueada? Siempre mira los bloqueos globales; con tenantId, también los de esa empresa. */
export async function ipBlocked(ip, tenantId = null) {
  const r = await one("SELECT 1 FROM ip_blocks WHERE ip = ? AND tenant_id IN (0, ?) AND until > ? LIMIT 1", ip, Number(tenantId) || 0, now());
  return !!r;
}

export async function blockIp(ip, hours, reason, by, tenantId = 0) {
  const tid = Number(tenantId) || 0;
  const until = hours ? now() + hours * 3600 : now() + 100 * 365 * 24 * 3600;
  await run(
    `INSERT INTO ip_blocks (ip, tenant_id, reason, until, created_by) VALUES (?, ?, ?, ?, ?)
     ON CONFLICT(ip, tenant_id) DO UPDATE SET reason = excluded.reason, until = excluded.until, created_by = excluded.created_by`,
    ip, tid, reason || "", until, by,
  );
  // Las sesiones abiertas desde esa IP se cierran (solo las de la empresa, si el bloqueo es de una empresa).
  if (tid) await run("DELETE FROM sessions WHERE ip = ? AND tenant_id = ?", ip, tid);
  else await run("DELETE FROM sessions WHERE ip = ?", ip);
}
export const unblockIp = (ip, tenantId = 0) => run("DELETE FROM ip_blocks WHERE ip = ? AND tenant_id = ?", ip, Number(tenantId) || 0);

// ── Límites de intentos de ingreso (ventana de 15 minutos) ──
export const LIMITS = { window: 15 * 60, userIp: 5, ip: 30, user: 10, lockMinutes: 15 };

export async function loginAllowed(ip, username) {
  const since = now() - LIMITS.window;
  const r = await one(
    `SELECT
       SUM(CASE WHEN ip = ? AND username = ? THEN 1 ELSE 0 END) AS user_ip,
       SUM(CASE WHEN ip = ? THEN 1 ELSE 0 END) AS by_ip
     FROM login_attempts WHERE ok = 0 AND at > ?`,
    ip, username, ip, since,
  );
  if (Number(r?.user_ip ?? 0) >= LIMITS.userIp) return { ok: false, why: "usuario_ip" };
  if (Number(r?.by_ip ?? 0) >= LIMITS.ip) return { ok: false, why: "ip" };
  return { ok: true };
}

/** Registra el intento. Si un usuario acumula demasiados fallos (desde cualquier IP) se bloquea un rato. */
export async function recordLogin(ip, username, ok) {
  await run("INSERT INTO login_attempts (ip, username, ok, at) VALUES (?, ?, ?, ?)", ip, username, ok ? 1 : 0, now());
  if (ok) return { locked: false };
  const r = await one("SELECT COUNT(*) AS n FROM login_attempts WHERE ok = 0 AND username = ? AND at > ?", username, now() - LIMITS.window);
  if (Number(r?.n ?? 0) >= LIMITS.user) {
    await run("UPDATE users SET locked_until = ? WHERE username = ?", now() + LIMITS.lockMinutes * 60, username);
    return { locked: true };
  }
  return { locked: false };
}

/** Purga: intentos de más de 1 día y eventos de más de 90 días. */
export async function purgeOld() {
  await run("DELETE FROM login_attempts WHERE at < ?", now() - 24 * 3600);
  await run("DELETE FROM security_events WHERE at < ?", now() - 90 * 24 * 3600);
  await run("DELETE FROM sessions WHERE expires_at < ?", now());
}

export async function recentEvents(tenantId, { limit = 200, kind = "" } = {}) {
  const where = ["(tenant_id = ? OR (tenant_id IS NULL AND ? IS NULL))"];
  const args = [tenantId, tenantId];
  if (kind) { where.push("kind = ?"); args.push(kind); }
  return all(`SELECT * FROM security_events WHERE ${where.join(" AND ")} ORDER BY at DESC LIMIT ${Number(limit)}`, ...args);
}

/** Contraseña: mínimo 10 caracteres, con letras y números, y distinta del usuario. */
export function passwordProblem(pw, username = "") {
  pw = String(pw ?? "");
  if (pw.length < 10) return "La contraseña debe tener al menos 10 caracteres.";
  if (pw.length > 200) return "La contraseña es demasiado larga.";
  if (!/[a-zA-Z]/.test(pw) || !/\d/.test(pw)) return "La contraseña debe combinar letras y números.";
  if (username && pw.toLowerCase().includes(String(username).toLowerCase())) return "La contraseña no puede contener el usuario.";
  return null;
}
