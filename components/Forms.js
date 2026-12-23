"use client";
// Formularios con acción de servidor y botones de una sola acción.
import { useActionState, useTransition, useState, useRef, useEffect } from "react";

/** Formulario que muestra el mensaje de la acción y se limpia al guardar. */
export function ActionForm({ action, children, submit = "Guardar", className = "form-grid", reset = true }) {
  const [state, run, pending] = useActionState(action, null);
  const ref = useRef(null);
  useEffect(() => { if (state?.ok && reset) ref.current?.reset(); }, [state, reset]);
  return (
    <form ref={ref} action={run}>
      {state?.error ? <div className="notice err" role="alert">{state.error}</div> : null}
      {state?.ok ? <div className="notice ok" role="status">{state.ok}</div> : null}
      {state?.secret ? <div className="notice info" role="status"><b>Cópiala ahora, no se vuelve a mostrar:</b><div className="code" style={{ marginTop: 6 }}>{state.secret}</div></div> : null}
      <div className={className}>{children}</div>
      <div style={{ marginTop: 12 }}><button className="btn btn-primary" type="submit" disabled={pending}>{pending ? "Guardando…" : submit}</button></div>
    </form>
  );
}

/** Botón que ejecuta una acción con confirmación opcional. */
export function ActionButton({ action, args = [], label, confirm: ask, className = "btn btn-sm", done }) {
  const [pending, start] = useTransition();
  const [err, setErr] = useState("");
  const [ok, setOk] = useState(false);
  return (
    <span style={{ display: "inline-flex", gap: 6, alignItems: "center" }}>
      <button type="button" className={className} disabled={pending || (ok && done)} onClick={() => {
        if (ask && !window.confirm(ask)) return;
        start(async () => { setErr(""); const r = await action(...args); if (r?.error) setErr(r.error); else setOk(true); });
      }}>{pending ? "…" : ok && done ? done : label}</button>
      {err ? <span style={{ color: "var(--crit)", fontSize: 12 }}>{err}</span> : null}
    </span>
  );
}

export function Field({ label, name, children, ...p }) {
  return (
    <div className="field">
      <label htmlFor={`in-${name}`}>{label}</label>
      {children ?? <input id={`in-${name}`} name={name} className="input" {...p} />}
    </div>
  );
}
