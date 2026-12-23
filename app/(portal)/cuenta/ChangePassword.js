"use client";
import { useActionState } from "react";
import { changePasswordAction } from "@/app/actions/auth";

export default function ChangePassword() {
  const [state, action, pending] = useActionState(changePasswordAction, null);
  return (
    <form action={action} className="stack" style={{ gap: 12 }}>
      {state?.error ? <div className="notice err" role="alert">{state.error}</div> : null}
      {state?.ok ? <div className="notice ok" role="status">{state.ok} <a href="/">Ir al inicio</a></div> : null}
      <div className="field"><label htmlFor="actual">Contraseña actual</label><input id="actual" name="actual" type="password" className="input" autoComplete="current-password" required /></div>
      <div className="field"><label htmlFor="nueva">Nueva contraseña</label><input id="nueva" name="nueva" type="password" className="input" autoComplete="new-password" minLength={10} required /></div>
      <div className="field"><label htmlFor="repite">Repite la nueva contraseña</label><input id="repite" name="repite" type="password" className="input" autoComplete="new-password" minLength={10} required /></div>
      <div><button className="btn btn-primary" type="submit" disabled={pending}>{pending ? "Guardando…" : "Guardar contraseña"}</button></div>
    </form>
  );
}
