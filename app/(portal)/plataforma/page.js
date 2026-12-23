import { requireUser } from "@/lib/auth";
import { all } from "@/lib/db";
import { listTenants } from "@/lib/tenants";
import { recentEvents } from "@/lib/security";
import { num, fmtDateTime } from "@/lib/format";
import { PageHead, Kpi } from "@/components/ui";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { createTenantAction, setTenantActiveAction, seedTenantDemoAction, globalBlockIpAction, globalUnblockIpAction, enterTenantAction } from "@/app/actions/platform";

export const metadata = { title: "Plataforma" };

export default async function Plataforma() {
  await requireUser("plataforma");
  const now = Math.floor(Date.now() / 1000);
  const [tenants, ips, events, fails] = await Promise.all([
    listTenants(),
    all("SELECT * FROM ip_blocks WHERE tenant_id = 0 AND until > ? ORDER BY created_at DESC", now),
    recentEvents(null, { limit: 30 }),
    all("SELECT ip, COUNT(*) AS n FROM security_events WHERE kind IN ('login_fallido','login_limitado','cuenta_bloqueada') AND at > ? GROUP BY ip ORDER BY n DESC LIMIT 8", now - 86400),
  ]);
  const ts = (sec) => fmtDateTime(new Date(sec * 1000).toISOString());
  return (
    <>
      <PageHead crumb="Plataforma" title="Clientes de FluxGuard" desc="Crea una empresa por cliente: sus datos, usuarios, reglas y llaves quedan aislados de los demás." />
      <div className="kpis">
        <Kpi tone="accent" label="Empresas" value={num(tenants.length)} note={`${num(tenants.filter((t) => t.active).length)} activas`} />
        <Kpi label="Usuarios" value={num(tenants.reduce((s, t) => s + Number(t.usuarios), 0))} />
        <Kpi label="Movimientos monitoreados" value={num(tenants.reduce((s, t) => s + Number(t.movimientos), 0))} />
      </div>
      <div className="card card-pad" style={{ marginBottom: 16 }}>
        <h2>Nueva empresa</h2>
        <div className="sub" style={{ marginBottom: 12 }}>Se crea con su primer usuario administrador y una contraseña temporal.</div>
        <ActionForm action={createTenantAction} submit="Crear empresa">
          <Field label="Nombre de la empresa" name="name" required maxLength={120} />
          <Field label="Moneda" name="currency">
            <select id="in-currency" name="currency" className="input" defaultValue="COP">
              {["COP", "USD", "MXN", "PEN", "CLP", "EUR"].map((c) => <option key={c}>{c}</option>)}
            </select>
          </Field>
          <Field label="Zona horaria (minutos frente a UTC)" name="tz" type="number" defaultValue="-300" min="-720" max="840" />
          <Field label="Usuario administrador" name="admin_user" required maxLength={40} autoComplete="off" />
          <Field label="Nombre del administrador" name="admin_name" maxLength={120} />
          <Field label="Datos" name="demo">
            <select id="in-demo" name="demo" className="input" defaultValue="0">
              <option value="0">Empezar vacía</option>
              <option value="1">Cargar demo</option>
            </select>
          </Field>
        </ActionForm>
      </div>
      <div className="card" style={{ marginBottom: 16 }}>
        <div className="table-wrap">
          <table className="t">
            <thead><tr><th>Empresa</th><th>Moneda</th><th className="r">Usuarios</th><th className="r">Movimientos</th><th>Creada</th><th>Estado</th><th>Acciones</th></tr></thead>
            <tbody>{tenants.length ? tenants.map((t) => (
              <tr key={t.id}>
                <td>{t.name}<div className="muted">{t.slug}</div></td><td>{t.currency}</td>
                <td className="r">{num(t.usuarios)}</td><td className="r">{num(t.movimientos)}</td><td className="muted">{t.created_at.slice(0, 10)}</td>
                <td>{t.active ? <span className="badge b-good">Activa</span> : <span className="badge b-mute">Desactivada</span>}</td>
                <td style={{ display: "flex", gap: 6, flexWrap: "wrap" }}>
                  <ActionButton action={enterTenantAction} args={[t.id]} label="Entrar" className="btn btn-sm btn-dark" />
                  <ActionButton action={seedTenantDemoAction} args={[t.id]} label="Cargar demo" confirm={`Esto BORRA los datos de "${t.name}" y carga la demo. ¿Continuar?`} done="Demo cargada" />
                  <ActionButton action={setTenantActiveAction} args={[t.id, !t.active]} label={t.active ? "Desactivar" : "Activar"} className={`btn btn-sm${t.active ? " btn-danger" : ""}`}
                    confirm={t.active ? `¿Desactivar "${t.name}"? Sus usuarios no podrán entrar.` : undefined} done="Listo" />
                </td>
              </tr>
            )) : <tr><td colSpan={7} className="muted">Todavía no hay empresas.</td></tr>}</tbody>
          </table>
        </div>
      </div>
      <div className="grid g-2">
        <div className="card card-pad">
          <h2>Bloqueo global de IP</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Aplica a todas las empresas.</div>
          <ActionForm action={globalBlockIpAction} submit="Bloquear IP">
            <Field label="IP" name="ip" required maxLength={45} />
            <Field label="Horas (vacío = indefinido)" name="hours" type="number" min="1" />
            <Field label="Motivo" name="reason" maxLength={200} />
          </ActionForm>
          {ips.length ? (
            <table className="t" style={{ marginTop: 14 }}>
              <tbody>{ips.map((b) => <tr key={b.ip}><td className="mono">{b.ip}</td><td>{b.reason}</td><td><ActionButton action={globalUnblockIpAction} args={[b.ip]} label="Desbloquear" done="Listo" /></td></tr>)}</tbody>
            </table>
          ) : null}
          {fails.length ? (
            <>
              <h2 style={{ marginTop: 18, fontSize: 14 }}>IPs con más fallos de ingreso (24 h)</h2>
              <table className="t" style={{ marginTop: 6 }}><tbody>{fails.map((f) => <tr key={f.ip}><td className="mono">{f.ip}</td><td className="r">{num(f.n)}</td></tr>)}</tbody></table>
            </>
          ) : null}
        </div>
        <div className="card">
          <div className="card-head"><div><h2>Eventos de plataforma</h2><div className="sub">Sin empresa asociada (ingresos de Plataforma, intentos con usuarios que no existen)</div></div></div>
          <div className="table-wrap" style={{ marginTop: 10, maxHeight: 420, overflowY: "auto" }}>
            <table className="t"><tbody>{events.map((e) => <tr key={e.id}><td className="muted" style={{ whiteSpace: "nowrap" }}>{ts(e.at)}</td><td>{e.kind}</td><td>{e.username ?? "—"}</td><td className="mono">{e.ip}</td></tr>)}</tbody></table>
          </div>
        </div>
      </div>
    </>
  );
}
