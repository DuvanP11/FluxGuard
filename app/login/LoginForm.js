"use client";
import { useState } from "react";

export default function LoginForm({ next }) {
  const [err, setErr] = useState("");
  const [busy, setBusy] = useState(false);
  const [show, setShow] = useState(false);

  async function submit(e) {
    e.preventDefault();
    setErr(""); setBusy(true);
    const f = new FormData(e.currentTarget);
    try {
      const r = await fetch("/api/auth/login", {
        method: "POST", headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ usuario: f.get("usuario"), password: f.get("password"), next }),
      });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) { setErr(j.error || "No se pudo iniciar sesión."); setBusy(false); return; }
      window.location.assign(j.next || "/");
    } catch {
      setErr("No hay conexión con el servidor."); setBusy(false);
    }
  }

  return (
    <form onSubmit={submit} noValidate>
      {err ? <div className="notice err" role="alert">{err}</div> : null}
      <div className="field">
        <label htmlFor="usuario">Usuario</label>
        <input id="usuario" name="usuario" className="input" autoComplete="username" required maxLength={80} autoFocus />
      </div>
      <div className="field">
        <label htmlFor="password">Contraseña</label>
        <div style={{ position: "relative" }}>
          <input id="password" name="password" className="input" type={show ? "text" : "password"} autoComplete="current-password" required maxLength={200} style={{ width: "100%", paddingRight: 70 }} />
          <button type="button" onClick={() => setShow((v) => !v)} className="btn btn-sm" aria-label={show ? "Ocultar contraseña" : "Ver contraseña"} style={{ position: "absolute", right: 6, top: 6, height: 30, width: "auto" }}>{show ? "Ocultar" : "Ver"}</button>
        </div>
      </div>
      <button className="btn btn-primary" type="submit" disabled={busy}>{busy ? "Ingresando…" : "Ingresar"}</button>
    </form>
  );
}
