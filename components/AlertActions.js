"use client";
// Acciones sobre una alerta: tomarla, cerrarla (con resolución), descartarla o bloquear la cuenta.
import { useState, useTransition } from "react";
import { updateAlertAction } from "@/app/actions/alerts";
import { blockAccountAction } from "@/app/actions/blocks";

export default function AlertActions({ id, status, accountId, blocked }) {
  const [pending, start] = useTransition();
  const [mode, setMode] = useState(null);
  const [text, setText] = useState("");
  const [err, setErr] = useState("");
  const act = (fn) => start(async () => { setErr(""); const r = await fn(); if (r?.error) setErr(r.error); else { setMode(null); setText(""); } });

  if (status === "cerrada" || status === "descartada") {
    return <button className="btn btn-sm" disabled={pending} onClick={() => act(() => updateAlertAction(id, "abierta", ""))}>Reabrir</button>;
  }
  if (mode) {
    return (
      <div style={{ display: "flex", flexDirection: "column", gap: 6, minWidth: 220 }}>
        <textarea className="input" rows={2} maxLength={500} value={text} onChange={(e) => setText(e.target.value)}
          placeholder={mode === "bloquear" ? "Motivo del bloqueo" : mode === "cerrada" ? "¿Qué se encontró? (obligatorio)" : "Motivo para descartar"} />
        {err ? <span style={{ color: "var(--crit)", fontSize: 12 }}>{err}</span> : null}
        <div style={{ display: "flex", gap: 6 }}>
          <button className="btn btn-sm btn-dark" disabled={pending || text.trim().length < 3} onClick={() => act(() => (mode === "bloquear" ? blockAccountAction(accountId, text, id) : updateAlertAction(id, mode, text)))}>
            {pending ? "Guardando…" : "Confirmar"}
          </button>
          <button className="btn btn-sm" onClick={() => setMode(null)}>Cancelar</button>
        </div>
      </div>
    );
  }
  return (
    <div style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
      {status === "abierta" ? <button className="btn btn-sm" disabled={pending} onClick={() => act(() => updateAlertAction(id, "en_revision", ""))}>Tomar</button> : null}
      <button className="btn btn-sm" onClick={() => setMode("cerrada")}>Cerrar</button>
      <button className="btn btn-sm" onClick={() => setMode("descartada")}>Descartar</button>
      {accountId && !blocked ? <button className="btn btn-sm btn-danger" onClick={() => setMode("bloquear")}>Bloquear cuenta</button> : null}
      {err ? <span style={{ color: "var(--crit)", fontSize: 12 }}>{err}</span> : null}
    </div>
  );
}
