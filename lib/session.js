// Cookie de sesión de FluxGuard: "<id>.<firma>". El id es aleatorio (32 bytes) y en la base solo se guarda
// su hash SHA-256 (lib/auth.js), así que una copia de la base no sirve para entrar. La firma HMAC deja que el
// middleware descarte cookies inventadas sin tocar la base. Solo usa Web Crypto: corre en middleware y rutas.

const PROD = process.env.NODE_ENV === "production";
// __Host-: el navegador solo la acepta con Secure, Path=/ y sin Domain (no la puede plantar un subdominio).
export const COOKIE = PROD ? "__Host-fg" : "fg_session";
export const SESSION_HOURS = 12;

export function authSecret() {
  const s = process.env.AUTH_SECRET?.trim();
  if (s && s.length >= 32) return s;
  if (PROD) throw new Error("Falta AUTH_SECRET (mínimo 32 caracteres) en las variables de entorno.");
  return "solo-desarrollo-local-no-usar-en-produccion-fluxguard";
}

const enc = new TextEncoder();
export const b64url = (buf) =>
  btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

async function hmac(data) {
  const key = await crypto.subtle.importKey("raw", enc.encode(authSecret()), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return b64url(await crypto.subtle.sign("HMAC", key, enc.encode(data)));
}
export async function sha256(text) {
  return b64url(await crypto.subtle.digest("SHA-256", enc.encode(String(text))));
}
export function sameText(a, b) {
  a = String(a); b = String(b);
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

export async function newSessionToken() {
  const raw = b64url(crypto.getRandomValues(new Uint8Array(32)));
  return { raw, cookie: `${raw}.${await hmac("s:" + raw)}` };
}
/** Devuelve el id crudo si la firma es válida; si no, null. */
export async function readSessionCookie(value) {
  const [raw, sig] = String(value ?? "").split(".");
  if (!raw || !sig || raw.length < 40) return null;
  return sameText(sig, await hmac("s:" + raw)) ? raw : null;
}

export function sessionCookieHeader(value, maxAgeSec) {
  return `${COOKIE}=${value}; Path=/; Max-Age=${maxAgeSec}; HttpOnly; SameSite=Strict${PROD ? "; Secure" : ""}`;
}
