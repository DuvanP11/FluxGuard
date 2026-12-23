import { NextResponse } from "next/server";
import { COOKIE, readSessionCookie } from "./lib/session.js";

// Rutas sin sesión: ingreso, salud del servicio y la API de integración (esa exige su propia llave).
const OPEN = ["/login", "/api/auth/login", "/api/health", "/api/ingest"];
// Rutas que buscan los bots de escaneo: se cortan en la puerta.
const PROBES = /^\/(wp-admin|wp-login|wordpress|phpmyadmin|\.env|\.git|config\.php|xmlrpc\.php|admin\.php|cgi-bin|vendor\/phpunit)/i;

function csp(nonce) {
  const dev = process.env.NODE_ENV !== "production";
  return [
    "default-src 'self'",
    // Solo los scripts que Next marca con el nonce de esta respuesta (más los que ellos cargan).
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${dev ? " 'unsafe-eval'" : ""}`,
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self'",
    `connect-src 'self'${dev ? " ws: wss:" : ""}`,
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    "frame-src 'none'",
    "worker-src 'self' blob:",
    "manifest-src 'self'",
    ...(dev ? [] : ["upgrade-insecure-requests"]),
  ].join("; ");
}

export async function middleware(req) {
  const { pathname, search } = req.nextUrl;
  if (PROBES.test(pathname)) return new NextResponse(null, { status: 404 });

  const isApi = pathname.startsWith("/api/");
  // CSRF: todo cambio (POST, PUT, DELETE, server actions) debe venir de las propias páginas de FluxGuard.
  // La API de integración queda fuera: no usa cookies, la autoriza una llave en la cabecera.
  if (!["GET", "HEAD", "OPTIONS"].includes(req.method) && !pathname.startsWith("/api/ingest")) {
    const origin = req.headers.get("origin");
    let host = "";
    try { host = origin ? new URL(origin).host : ""; } catch { host = "?"; }
    if (host !== req.headers.get("host")) {
      return NextResponse.json({ error: "Origen no permitido." }, { status: 403 });
    }
  }

  const open = OPEN.some((p) => pathname === p || pathname.startsWith(p + "/"));
  if (!open && !(await readSessionCookie(req.cookies.get(COOKIE)?.value))) {
    if (isApi) return NextResponse.json({ error: "Inicia sesión para continuar." }, { status: 401 });
    const to = new URL("/login", req.url);
    if (pathname !== "/") to.searchParams.set("next", pathname + search);
    return NextResponse.redirect(to);
  }

  // CSP con nonce: Next lo lee de la cabecera de la petición y lo pone en sus <script>.
  const nonce = btoa(crypto.randomUUID());
  const policy = csp(nonce);
  const reqHeaders = new Headers(req.headers);
  reqHeaders.set("x-nonce", nonce);
  reqHeaders.set("content-security-policy", policy);
  const res = NextResponse.next({ request: { headers: reqHeaders } });
  res.headers.set("Content-Security-Policy", policy);
  // Nada del portal debe quedar en caché de navegadores ni proxies (datos financieros).
  if (!pathname.startsWith("/_next/")) res.headers.set("Cache-Control", "no-store");
  return res;
}

export const config = {
  matcher: ["/((?!_next/static|_next/image|favicon\\.svg|logo\\.svg|fonts/|robots\\.txt|\\.well-known/).*)"],
};
