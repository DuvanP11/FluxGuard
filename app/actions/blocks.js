"use server";
import { revalidatePath } from "next/cache";
import { requireAction } from "@/lib/auth";
import { one, run } from "@/lib/db";
import { logEvent } from "@/lib/security";

/** Bloquea una cuenta. Si viene de una alerta, la alerta queda cerrada con el motivo. */
export async function blockAccountAction(accountId, reason, alertId = null, until = null) {
  try {
    const u = await requireAction("op.bloqueos", "edit");
    const acc = await one("SELECT id, code, blocked FROM accounts WHERE id = ? AND tenant_id = ?", Number(accountId), u.tid);
    if (!acc) return { error: "Cuenta no encontrada." };
    if (acc.blocked) return { error: "La cuenta ya está bloqueada." };
    const why = String(reason ?? "").trim().slice(0, 300);
    if (why.length < 3) return { error: "Escribe el motivo del bloqueo." };
    const hasta = /^\d{4}-\d{2}-\d{2}$/.test(String(until ?? "")) ? until : null;
    await run("INSERT INTO blocks (tenant_id, account_id, reason, until, created_by) VALUES (?, ?, ?, ?, ?)", u.tid, acc.id, why, hasta, u.name);
    await run("UPDATE accounts SET blocked = 1 WHERE id = ? AND tenant_id = ?", acc.id, u.tid);
    if (alertId) {
      await run("UPDATE alerts SET status = 'cerrada', resolution = ?, assigned = ?, updated_at = datetime('now') WHERE id = ? AND tenant_id = ?",
        `Cuenta bloqueada: ${why}`, u.name, Number(alertId), u.tid);
    }
    await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "cuenta_bloqueada_manual", detail: acc.code });
    revalidatePath("/", "layout");
    return { ok: true };
  } catch (e) {
    return { error: e.message };
  }
}

export async function liftBlockAction(blockId) {
  try {
    const u = await requireAction("op.bloqueos", "edit");
    const b = await one("SELECT b.id, b.account_id, a.code FROM blocks b JOIN accounts a ON a.id = b.account_id WHERE b.id = ? AND b.tenant_id = ? AND b.active = 1", Number(blockId), u.tid);
    if (!b) return { error: "Bloqueo no encontrado o ya levantado." };
    await run("UPDATE blocks SET active = 0, lifted_by = ?, lifted_at = datetime('now') WHERE id = ?", u.name, b.id);
    const still = await one("SELECT 1 FROM blocks WHERE account_id = ? AND tenant_id = ? AND active = 1", b.account_id, u.tid);
    if (!still) await run("UPDATE accounts SET blocked = 0 WHERE id = ? AND tenant_id = ?", b.account_id, u.tid);
    await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "bloqueo_levantado", detail: b.code });
    revalidatePath("/", "layout");
    return { ok: true };
  } catch (e) {
    return { error: e.message };
  }
}

/** Formulario de Bloqueos: busca la cuenta por código. */
export async function blockByCodeAction(_prev, form) {
  const code = String(form.get("code") ?? "").trim();
  const u = await requireAction("op.bloqueos", "edit").catch((e) => ({ err: e.message }));
  if (u.err) return { error: u.err };
  const acc = await one("SELECT id FROM accounts WHERE tenant_id = ? AND code = ?", u.tid, code);
  if (!acc) return { error: `No existe una cuenta con el código "${code}".` };
  const r = await blockAccountAction(acc.id, form.get("reason"), null, form.get("until"));
  return r.error ? r : { ok: `Cuenta ${code} bloqueada.` };
}
