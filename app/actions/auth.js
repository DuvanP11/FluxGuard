"use server";
import { redirect } from "next/navigation";
import { headers } from "next/headers";
import { logout, currentUser, verifyPassword, hashPassword } from "@/lib/auth";
import { one, run } from "@/lib/db";
import { passwordProblem, logEvent, clientIp } from "@/lib/security";

export async function logoutAction() {
  await logout();
  redirect("/login");
}

/** Cambio de contraseña propio. Cierra las demás sesiones del usuario. */
export async function changePasswordAction(_prev, form) {
  const u = await currentUser();
  if (!u) return { error: "Tu sesión terminó." };
  const actual = String(form.get("actual") ?? "");
  const nueva = String(form.get("nueva") ?? "");
  const repite = String(form.get("repite") ?? "");
  const row = await one("SELECT pass_hash FROM users WHERE id = ?", u.id);
  if (!(await verifyPassword(actual, row?.pass_hash))) return { error: "La contraseña actual no es correcta." };
  if (nueva !== repite) return { error: "Las contraseñas nuevas no coinciden." };
  if (nueva === actual) return { error: "La nueva contraseña debe ser distinta de la actual." };
  const p = passwordProblem(nueva, u.username);
  if (p) return { error: p };
  await run("UPDATE users SET pass_hash = ?, must_change = 0 WHERE id = ?", await hashPassword(nueva), u.id);
  await run("DELETE FROM sessions WHERE user_id = ? AND id_hash != ?", u.id, u.sessionHash);
  await logEvent({ tenantId: u.tid, userId: u.id, username: u.username, kind: "password_cambiada", ip: clientIp(await headers()) });
  return { ok: "Contraseña actualizada. Se cerraron tus otras sesiones." };
}
