import { NextResponse } from "next/server";
import { currentUser } from "@/lib/auth";
import { can } from "@/lib/access";
import { range } from "@/lib/format";
import { buildReport, quarterRange, REPORTS } from "@/lib/reports";
import { logEvent } from "@/lib/security";

export const runtime = "nodejs";
export const maxDuration = 60;

export async function GET(req, { params }) {
  const u = await currentUser();
  if (!u) return NextResponse.json({ error: "Inicia sesión para continuar." }, { status: 401 });
  if (!u.tenant || !can(u.role, "informes")) return NextResponse.json({ error: "No tienes permiso para descargar informes." }, { status: 403 });
  const { id } = await params;
  const report = REPORTS[id];
  if (!report) return NextResponse.json({ error: "Informe no encontrado." }, { status: 404 });
  const sp = Object.fromEntries(new URL(req.url).searchParams);
  const t = u.tenant;
  const rng = report.period === "trimestre" ? quarterRange(sp.anio || new Date().getUTCFullYear(), sp.trimestre || 1, t.tz) : range(sp, t.tz, 30);
  // Máximo un año por informe, para que la descarga no se coma la función.
  if ((new Date(rng.hasta) - new Date(rng.desde)) / 86400000 > 370) return NextResponse.json({ error: "El rango máximo es de un año." }, { status: 400 });
  const { buffer, filename } = await buildReport(id, t, rng, u);
  await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "informe_descargado", detail: `${id} ${rng.desde}..${rng.hasta}` });
  return new NextResponse(buffer, {
    headers: {
      "Content-Type": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
      "Content-Disposition": `attachment; filename="${filename}"`,
      "Cache-Control": "no-store",
    },
  });
}
