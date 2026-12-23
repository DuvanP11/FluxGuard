import { NextResponse } from "next/server";
import { headers } from "next/headers";
import { login } from "@/lib/auth";
import { ensurePlatformUser } from "@/lib/bootstrap";
import { purgeOld } from "@/lib/security";

export const runtime = "nodejs";

export async function POST(req) {
  if (Number(req.headers.get("content-length") || 0) > 4096) return NextResponse.json({ error: "Petición demasiado grande." }, { status: 413 });
  let body = {};
  try { body = await req.json(); } catch { return NextResponse.json({ error: "Datos no válidos." }, { status: 400 }); }
  await ensurePlatformUser();
  const h = await headers();
  const r = await login(body.usuario, String(body.password ?? "").slice(0, 200), h);
  // De vez en cuando, limpiar intentos y sesiones viejas.
  if (Math.random() < 0.05) purgeOld().catch(() => {});
  if (!r.ok) return NextResponse.json({ error: r.error }, { status: 401 });
  const next = typeof body.next === "string" && /^\/(?!\/)[\w\-/?=&.%]*$/.test(body.next) ? body.next : "/";
  const res = NextResponse.json({ ok: true, next: r.mustChange ? "/cuenta?cambiar=1" : next });
  res.headers.append("Set-Cookie", r.cookie);
  return res;
}
