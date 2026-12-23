"use client";
import { useState, useTransition } from "react";
import { ROLES, TENANT_ROLES } from "@/lib/access";
import { setUserRoleAction, resetPasswordAction } from "@/app/actions/admin";

export function RoleSelect({ id, role }) {
  const [pending, start] = useTransition();
  const [msg, setMsg] = useState("");
  return (
    <span style={{ display: "inline-flex", gap: 6, alignItems: "center" }}>
      <select className="input" style={{ height: 30 }} defaultValue={role} disabled={pending} aria-label="Rol"
        onChange={(e) => {
          const f = new FormData(); f.set("id", String(id)); f.set("role", e.target.value);
          start(async () => { const r = await setUserRoleAction(null, f); setMsg(r?.error || "Guardado"); });
        }}>
        {TENANT_ROLES.map((r) => <option key={r} value={r}>{ROLES[r].name}</option>)}
      </select>
      {msg ? <span className="muted">{msg}</span> : null}
    </span>
  );
}

export function ResetPassword({ id }) {
  const [pending, start] = useTransition();
  const [res, setRes] = useState(null);
  if (res?.secret) return <span className="code" style={{ padding: "4px 8px" }} title="Contraseña temporal: cópiala ahora">{res.secret}</span>;
  return (
    <span>
      <button className="btn btn-sm" type="button" disabled={pending} onClick={() => {
        if (!window.confirm("¿Generar una contraseña temporal nueva? Se cerrarán sus sesiones.")) return;
        start(async () => setRes(await resetPasswordAction(id)));
      }}>{pending ? "…" : "Restablecer contraseña"}</button>
      {res?.error ? <span style={{ color: "var(--crit)", fontSize: 12 }}> {res.error}</span> : null}
    </span>
  );
}
