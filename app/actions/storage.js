"use server";
import { revalidatePath } from "next/cache";
import { requireAction } from "@/lib/auth";
import { one, run } from "@/lib/db";
import { parseMoney, todayLocal } from "@/lib/format";

/** Registro diario de almacenamiento (unidades en bodega de un cliente). */
export async function addStorageAction(_prev, form) {
  try {
    const u = await requireAction("op.storage", "edit");
    const t = u.tenant;
    const day = String(form.get("day") ?? "");
    if (!/^\d{4}-\d{2}-\d{2}$/.test(day) || day > todayLocal(t.tz)) return { error: "Fecha no válida (no puede ser futura)." };
    const acc = await one("SELECT id FROM accounts WHERE id = ? AND tenant_id = ?", Number(form.get("account")), t.id);
    if (!acc) return { error: "Elige el cliente." };
    const units = Number.parseInt(String(form.get("units") ?? ""), 10);
    if (!Number.isFinite(units) || units < 0 || units > 1e9) return { error: "Unidades no válidas." };
    const vol = Number(String(form.get("volume") ?? "0").replace(",", "."));
    if (!Number.isFinite(vol) || vol < 0 || vol > 1e7) return { error: "Volumen no válido." };
    const rate = parseMoney(form.get("rate") ?? "0", t.decimals);
    if (rate == null || rate < 0) return { error: "Tarifa no válida." };
    const warehouse = String(form.get("warehouse") ?? "").trim().slice(0, 60) || "Principal";
    const notes = String(form.get("notes") ?? "").trim().slice(0, 300);
    await run(
      "INSERT INTO storage_records (tenant_id, day, account_id, warehouse, units, volume_m3, rate, notes, created_by) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
      t.id, day, acc.id, warehouse, units, vol, rate, notes, u.name,
    );
    revalidatePath("/operacional/storage");
    return { ok: "Registro guardado." };
  } catch (e) {
    return { error: e.message };
  }
}

export async function deleteStorageAction(id) {
  try {
    const u = await requireAction("op.storage", "edit");
    await run("DELETE FROM storage_records WHERE id = ? AND tenant_id = ?", Number(id), u.tid);
    revalidatePath("/operacional/storage");
    return { ok: true };
  } catch (e) {
    return { error: e.message };
  }
}
