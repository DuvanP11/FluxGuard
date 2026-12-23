import { headers } from "next/headers";
import { requireUser } from "@/lib/auth";
import { all, one } from "@/lib/db";
import { num } from "@/lib/format";
import { TX_KINDS, TX_STATUS, ACC_KINDS, MAX_ROWS } from "@/lib/ingest";
import { PageHead, Kpi } from "@/components/ui";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { uploadCsvAction, createApiKeyAction, revokeApiKeyAction, seedDemoAction, clearDataAction } from "@/app/actions/admin";

export const metadata = { title: "Datos e integraciones" };

export default async function Datos() {
  const u = await requireUser("admin");
  const h = await headers();
  const origin = `${h.get("x-forwarded-proto") || "https"}://${h.get("host")}`;
  const [c, keys] = await Promise.all([
    one(`SELECT (SELECT COUNT(*) FROM accounts WHERE tenant_id = ?) AS cuentas, (SELECT COUNT(*) FROM transactions WHERE tenant_id = ?) AS movimientos,
                (SELECT MIN(ts) FROM transactions WHERE tenant_id = ?) AS desde, (SELECT MAX(ts) FROM transactions WHERE tenant_id = ?) AS hasta,
                (SELECT COUNT(*) FROM alerts WHERE tenant_id = ?) AS alertas`, u.tid, u.tid, u.tid, u.tid, u.tid),
    all("SELECT id, name, prefix, active, last_used, created_by, created_at FROM api_keys WHERE tenant_id = ? ORDER BY active DESC, created_at DESC", u.tid),
  ]);
  return (
    <>
      <PageHead crumb="Administración" title="Datos e integraciones" desc="Carga cuentas y movimientos por CSV o conecta tu sistema con la API. Cada carga corre las reglas y genera las alertas." />
      <div className="kpis">
        <Kpi tone="accent" label="Cuentas" value={num(c.cuentas)} />
        <Kpi label="Movimientos" value={num(c.movimientos)} note={c.desde ? `${c.desde.slice(0, 10)} a ${c.hasta.slice(0, 10)}` : "Sin datos"} />
        <Kpi label="Alertas generadas" value={num(c.alertas)} />
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card card-pad">
          <h2>Cargar CSV</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Separado por coma o punto y coma, con encabezados. Máximo {num(MAX_ROWS)} filas y 4 MB por archivo. Si un id ya existe, se actualiza.</div>
          <ActionForm action={uploadCsvAction} submit="Cargar" className="stack">
            <Field label="Qué vas a cargar" name="kind">
              <select id="in-kind" name="kind" className="input" defaultValue="movimientos">
                <option value="movimientos">Movimientos</option>
                <option value="cuentas">Cuentas</option>
              </select>
            </Field>
            <Field label="Archivo" name="file" type="file" accept=".csv,text/csv" required />
          </ActionForm>
          <details style={{ marginTop: 14 }}>
            <summary style={{ cursor: "pointer", color: "var(--text-2)" }}>Columnas esperadas</summary>
            <p style={{ fontSize: 13 }}><b>Cuentas:</b> codigo, nombre, tipo ({ACC_KINDS.join(", ")}), saldo, umbral (opcional).</p>
            <p style={{ fontSize: 13 }}><b>Movimientos:</b> id, fecha (ISO o AAAA-MM-DD HH:MM en hora local), tipo ({TX_KINDS.join(", ")}), monto, cuenta, estado ({TX_STATUS.join(", ")}), canal, metodo, contraparte, referencia, codigo_promo. Si la cuenta no existe, se crea.</p>
            <div className="code">{`id,fecha,tipo,monto,cuenta,estado,canal\nTX-1001,2026-12-01 09:30,cash_out,250000,CL-0001,aprobada,ATM`}</div>
          </details>
        </div>
        <div className="card card-pad">
          <h2>API de integración</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Tu sistema envía los datos con una llave. Las llaves se guardan cifradas (hash): solo se ven al crearlas.</div>
          <ActionForm action={createApiKeyAction} submit="Crear llave" className="stack">
            <Field label="Nombre de la llave" name="name" placeholder="Core bancario" required maxLength={80} />
          </ActionForm>
          <div className="code" style={{ marginTop: 14 }}>{`POST ${origin}/api/ingest/movimientos
Authorization: Bearer fg_…
Content-Type: application/json

{ "rows": [ { "id": "TX-1001", "fecha": "2026-12-01T14:30:00Z",
  "tipo": "cash_out", "monto": 250000, "cuenta": "CL-0001",
  "estado": "aprobada", "canal": "ATM" } ] }`}</div>
          <p className="muted" style={{ fontSize: 12 }}>También <code>/api/ingest/cuentas</code>, o el mismo formato en CSV con <code>Content-Type: text/csv</code>. Máximo {num(MAX_ROWS)} filas por envío.</p>
        </div>
      </div>
      <div className="card" style={{ marginBottom: 16 }}>
        <div className="card-head"><div><h2>Llaves de API</h2></div></div>
        <div className="table-wrap" style={{ marginTop: 10 }}>
          <table className="t">
            <thead><tr><th>Nombre</th><th>Inicio</th><th>Creada</th><th>Último uso</th><th>Estado</th><th /></tr></thead>
            <tbody>{keys.length ? keys.map((k) => (
              <tr key={k.id}>
                <td>{k.name}</td><td className="mono">{k.prefix}…</td><td className="muted">{k.created_at} · {k.created_by}</td>
                <td className="muted">{k.last_used ?? "Nunca"}</td>
                <td>{k.active ? <span className="badge b-good">Activa</span> : <span className="badge b-mute">Revocada</span>}</td>
                <td>{k.active ? <ActionButton action={revokeApiKeyAction} args={[k.id]} label="Revocar" className="btn btn-sm btn-danger" confirm={`¿Revocar la llave "${k.name}"? El sistema que la use dejará de enviar datos.`} done="Revocada" /> : null}</td>
              </tr>
            )) : <tr><td colSpan={6} className="muted">Todavía no hay llaves.</td></tr>}</tbody>
          </table>
        </div>
      </div>
      <div className="grid g-2">
        <div className="card card-pad">
          <h2>Datos de demostración</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Reemplaza los datos actuales con ~60 días de movimientos ficticios y anomalías sembradas, para mostrar FluxGuard.</div>
          <ActionButton action={seedDemoAction} label="Cargar demo" className="btn btn-dark" confirm="Esto BORRA los datos actuales de la empresa y carga la demo. ¿Continuar?" done="Demo cargada" />
        </div>
        <div className="card card-pad">
          <h2>Borrar datos</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Borra cuentas, movimientos, storage, alertas y bloqueos. No toca usuarios, reglas ni llaves.</div>
          <ActionForm action={clearDataAction} submit="Borrar todo" className="stack">
            <Field label={`Escribe "${u.tenant.name}" para confirmar`} name="confirm" required autoComplete="off" />
          </ActionForm>
        </div>
      </div>
    </>
  );
}
