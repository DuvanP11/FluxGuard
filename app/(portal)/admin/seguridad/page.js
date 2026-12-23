import { headers } from "next/headers";
import { requireUser } from "@/lib/auth";
import { all } from "@/lib/db";
import { recentEvents, clientIp } from "@/lib/security";
import { fmtDateTime, num } from "@/lib/format";
import { PageHead, Kpi, readSp } from "@/components/ui";
import Filters, { Select } from "@/components/Filters";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { blockIpAction, unblockIpAction, closeSessionAction } from "@/app/actions/admin";

export const metadata = { title: "Seguridad" };
const LABEL = {
  login_ok: "Ingreso correcto", login_fallido: "Ingreso fallido", login_limitado: "Ingreso frenado por intentos", cuenta_bloqueada: "Usuario bloqueado por intentos",
  login_cuenta_bloqueada: "Intento con usuario bloqueado", ip_bloqueada: "Intento desde IP bloqueada", logout: "Cierre de sesión", password_cambiada: "Contraseña cambiada",
  permiso_denegado: "Permiso denegado", usuario_creado: "Usuario creado", usuario_desactivado: "Usuario desactivado", usuario_activado: "Usuario activado",
  rol_cambiado: "Rol cambiado", password_restablecida: "Contraseña restablecida", api_key_creada: "Llave de API creada", api_key_revocada: "Llave de API revocada",
  api_key_invalida: "Llave de API no válida", ingesta_api: "Datos recibidos por API", carga_csv: "Carga CSV", demo_cargada: "Demo cargada", datos_borrados: "Datos borrados",
  reglas_actualizadas: "Reglas actualizadas", ip_bloqueada_manual: "IP bloqueada", ip_desbloqueada: "IP desbloqueada", sesion_cerrada_admin: "Sesión cerrada por admin",
  empresa_actualizada: "Empresa actualizada", informe_descargado: "Informe descargado", cuenta_bloqueada_manual: "Cuenta bloqueada", bloqueo_levantado: "Bloqueo levantado",
};
const RISKY = new Set(["login_fallido", "login_limitado", "cuenta_bloqueada", "login_cuenta_bloqueada", "ip_bloqueada", "permiso_denegado", "api_key_invalida"]);

export default async function Seguridad({ searchParams }) {
  const u = await requireUser("admin");
  const t = u.tenant;
  const sp = await readSp(searchParams);
  const myIp = clientIp(await headers());
  const now = Math.floor(Date.now() / 1000);
  const [events, sessions, ips, fails] = await Promise.all([
    recentEvents(u.tid, { limit: 200, kind: sp.kind }),
    all(`SELECT s.id_hash, s.ip, s.agent, s.last_seen, s.expires_at, u.username, u.name FROM sessions s JOIN users u ON u.id = s.user_id
          WHERE s.tenant_id = ? AND s.expires_at > ? ORDER BY s.last_seen DESC`, u.tid, now),
    all("SELECT * FROM ip_blocks WHERE tenant_id = ? AND until > ? ORDER BY created_at DESC", u.tid, now),
    all("SELECT COUNT(*) AS n FROM security_events WHERE tenant_id = ? AND kind IN ('login_fallido','cuenta_bloqueada','login_limitado') AND at > ?", u.tid, now - 86400),
  ]);
  const ts = (sec) => fmtDateTime(new Date(sec * 1000).toISOString(), t.tz);
  return (
    <>
      <PageHead crumb="Administración" title="Seguridad" desc="Registro de eventos (se guarda 90 días), sesiones abiertas e IPs bloqueadas." />
      <div className="kpis">
        <Kpi tone={fails[0].n ? "warn" : ""} label="Ingresos fallidos (24 h)" value={num(fails[0].n)} />
        <Kpi tone="accent" label="Sesiones abiertas" value={num(sessions.length)} />
        <Kpi label="IPs bloqueadas" value={num(ips.length)} note={`Tu IP: ${myIp}`} />
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>Sesiones abiertas</h2><div className="sub">Cerrarla obliga a la persona a ingresar de nuevo</div></div></div>
          <div className="table-wrap" style={{ marginTop: 10 }}>
            <table className="t">
              <thead><tr><th>Usuario</th><th>IP</th><th>Última actividad</th><th /></tr></thead>
              <tbody>{sessions.map((s) => (
                <tr key={s.id_hash}>
                  <td>{s.name}<div className="muted" title={s.agent}>@{s.username}</div></td><td className="mono">{s.ip}</td><td className="muted">{ts(s.last_seen)}</td>
                  <td>{s.id_hash === u.sessionHash ? <span className="muted">Esta sesión</span> : <ActionButton action={closeSessionAction} args={[s.id_hash]} label="Cerrar" done="Cerrada" />}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
        </div>
        <div className="card card-pad">
          <h2>Bloquear una IP</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Nadie de tu empresa podrá ingresar desde esa IP y sus sesiones abiertas se cierran.</div>
          <ActionForm action={blockIpAction} submit="Bloquear IP">
            <Field label="IP" name="ip" required maxLength={45} placeholder="203.0.113.10" />
            <Field label="Horas (vacío = indefinido)" name="hours" type="number" min="1" />
            <Field label="Motivo" name="reason" maxLength={200} />
          </ActionForm>
          {ips.length ? (
            <table className="t" style={{ marginTop: 14 }}>
              <thead><tr><th>IP</th><th>Motivo</th><th>Hasta</th><th /></tr></thead>
              <tbody>{ips.map((b) => (
                <tr key={b.ip}><td className="mono">{b.ip}</td><td>{b.reason || "—"}<div className="muted">{b.created_by}</div></td>
                  <td className="muted">{b.until - now > 50 * 365 * 86400 ? "Indefinido" : ts(b.until)}</td>
                  <td><ActionButton action={unblockIpAction} args={[b.ip]} label="Desbloquear" done="Listo" /></td></tr>
              ))}</tbody>
            </table>
          ) : null}
        </div>
      </div>
      <Filters base="/admin/seguridad" sp={sp} dates={false}>
        <Select name="kind" label="Evento" value={sp.kind} options={Object.entries(LABEL)} all="Todos" />
      </Filters>
      <div className="card">
        <div className="table-wrap">
          <table className="t">
            <thead><tr><th>Fecha</th><th>Evento</th><th>Usuario</th><th>IP</th><th>Detalle</th></tr></thead>
            <tbody>{events.length ? events.map((e) => (
              <tr key={e.id}>
                <td className="muted" style={{ whiteSpace: "nowrap" }}>{ts(e.at)}</td>
                <td>{RISKY.has(e.kind) ? <span className="badge b-warn">{LABEL[e.kind] ?? e.kind}</span> : LABEL[e.kind] ?? e.kind}</td>
                <td>{e.username ?? "—"}</td><td className="mono">{e.ip ?? "—"}</td><td className="muted" style={{ maxWidth: 360 }}>{e.detail ?? ""}</td>
              </tr>
            )) : <tr><td colSpan={5} className="muted">Sin eventos.</td></tr>}</tbody>
          </table>
        </div>
      </div>
    </>
  );
}
