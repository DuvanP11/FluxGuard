"use server";
import { revalidatePath } from "next/cache";
import { requireAction } from "@/lib/auth";
import { one, run } from "@/lib/db";

const STATES = ["abierta", "en_revision", "cerrada", "descartada"];

export async function updateAlertAction(id, status, note) {
  try {
    const u = await requireAction("op.auditorias", "edit");
    if (!STATES.includes(status)) return { error: "Estado no válido." };
    const a = await one("SELECT id FROM alerts WHERE id = ? AND tenant_id = ?", Number(id), u.tid);
    if (!a) return { error: "Alerta no encontrada." };
    const text = String(note ?? "").trim().slice(0, 500);
    if ((status === "cerrada" || status === "descartada") && text.length < 3) return { error: "Escribe la resolución." };
    await run(
      `UPDATE alerts SET status = ?, resolution = CASE WHEN ? = '' THEN resolution ELSE ? END, assigned = ?, updated_at = datetime('now')
        WHERE id = ? AND tenant_id = ?`,
      status, text, text, u.name, a.id, u.tid,
    );
    revalidatePath("/", "layout");
    return { ok: true };
  } catch (e) {
    return { error: e.message };
  }
}
