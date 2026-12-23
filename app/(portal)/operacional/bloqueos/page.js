import { requireUser } from "@/lib/auth";
import { can } from "@/lib/access";
import { all, one } from "@/lib/db";
import { num, fmtDay, todayLocal, fmtDateTime } from "@/lib/format";
import { alertsList } from "@/lib/queries";
import { PageHead, Kpi, Empty, readSp } from "@/components/ui";
import Filters, { Select, Search } from "@/components/Filters";
import { AlertTable } from "@/components/Tables";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { blockByCodeAction, liftBlockAction } from "@/app/actions/blocks";

export const metadata = { title: "Bloqueos" };
const utc = (s, tz) => (s ? fmtDateTime(s.replace(" ", "T") + "Z", tz) : "");

export default async function Bloqueos({ searchParams }) {
  const u = await requireUser("op.bloqueos");
  const t = u.tenant;
  const sp = await readSp(searchParams);
  const base = "/operacional/bloqueos";
  const estado = sp.estado || "activos";
  const w = ["b.tenant_id = ?"], args = [t.id];
  if (estado === "activos") w.push("b.active = 1");
  if (estado === "levantados") w.push("b.active = 0");
  if (sp.q) { w.push("(a.code LIKE ? OR a.name LIKE ? OR b.reason LIKE ?)"); args.push(...Array(3).fill(`%${sp.q.replace(/[%_]/g, "")}%`)); }
  const [rows, k, alerts] = await Promise.all([
    all(`SELECT b.*, a.code, a.name, a.kind,
            (SELECT COUNT(*) FROM transactions x WHERE x.account_id = b.account_id AND x.status = 'aprobada' AND x.ts >= replace(b.created_at, ' ', 'T') || '.000Z'
               AND (b.active = 1 OR x.ts < replace(b.lifted_at, ' ', 'T') || '.000Z')) AS mov_bloqueada
           FROM blocks b JOIN accounts a ON a.id = b.account_id WHERE ${w.join(" AND ")} ORDER BY b.active DESC, b.created_at DESC LIMIT 200`, ...args),
    one(`SELECT COALESCE(SUM(CASE WHEN active = 1 THEN 1 END), 0) AS activos, COALESCE(SUM(CASE WHEN active = 0 THEN 1 END), 0) AS levantados,
                COALESCE(SUM(CASE WHEN active = 1 AND until IS NOT NULL AND until < ? THEN 1 END), 0) AS vencidos FROM blocks WHERE tenant_id = ?`, todayLocal(t.tz), t.id),
    alertsList(t, { module: "bloqueos", status: "pendientes" }, 1),
  ]);
  const edit = can(u.role, "op.bloqueos", "edit");

  return (
    <>
      <PageHead crumb="Monitoreo Operacional" title="Bloqueos" desc="Cuentas bloqueadas, su motivo y vigencia. Un movimiento aprobado en una cuenta bloqueada genera una alerta alta." />
      <div className="kpis">
        <Kpi tone={k.activos ? "warn" : ""} label="Bloqueos activos" value={num(k.activos)} />
        <Kpi tone={k.vencidos ? "warn" : ""} label="Vencidos sin levantar" value={num(k.vencidos)} note="Su fecha límite ya pasó" />
        <Kpi label="Levantados" value={num(k.levantados)} />
        <Kpi tone={alerts.total ? "crit" : ""} label="Movimientos en cuentas bloqueadas" value={num(alerts.total)} note="Alertas pendientes" />
      </div>
      <div className="grid g-21" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>Alertas de cuentas bloqueadas</h2><div className="sub">Movimientos aprobados después del bloqueo</div></div></div>
          <div style={{ marginTop: 8 }}><AlertTable list={{ ...alerts, rows: alerts.rows.slice(0, 6) }} t={t} base={base} sp={sp} compact /></div>
        </div>
        <div className="card card-pad">
          <h2>Bloquear una cuenta</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Queda registrado quién bloqueó y por qué.</div>
          {edit ? (
            <ActionForm action={blockByCodeAction} submit="Bloquear" className="stack">
              <Field label="Código de la cuenta" name="code" required maxLength={80} />
              <Field label="Motivo" name="reason" required maxLength={300} minLength={3} />
              <Field label="Hasta (opcional)" name="until" type="date" min={todayLocal(t.tz)} />
            </ActionForm>
          ) : <p className="muted">Tu rol solo puede consultar.</p>}
        </div>
      </div>
      <Filters base={base} sp={sp} dates={false}>
        <Select name="estado" label="Estado" value={estado} all={null} options={[["activos", "Activos"], ["levantados", "Levantados"], ["todos", "Todos"]]} />
        <Search value={sp.q} placeholder="Cuenta, titular o motivo" />
      </Filters>
      <div className="card">
        {rows.length ? (
          <div className="table-wrap">
            <table className="t">
              <thead><tr><th>Cuenta</th><th>Motivo</th><th>Bloqueó</th><th>Hasta</th><th className="r">Mov. aprobados bloqueada</th><th>Estado</th>{edit ? <th /> : null}</tr></thead>
              <tbody>{rows.map((b) => (
                <tr key={b.id}>
                  <td>{b.name}<div className="muted">{b.code} · {b.kind}</div></td>
                  <td style={{ maxWidth: 300 }}>{b.reason}</td>
                  <td>{b.created_by}<div className="muted">{utc(b.created_at, t.tz)}</div></td>
                  <td>{b.until ? fmtDay(b.until) : "Indefinido"}</td>
                  <td className="r">{num(b.mov_bloqueada)}</td>
                  <td>{b.active ? <span className="badge b-crit">Activo</span> : <span className="badge b-mute">Levantado</span>}
                    {!b.active && b.lifted_by ? <div className="muted">{b.lifted_by} · {utc(b.lifted_at, t.tz)}</div> : null}</td>
                  {edit ? <td>{b.active ? <ActionButton action={liftBlockAction} args={[b.id]} label="Levantar" confirm={`¿Levantar el bloqueo de ${b.code}?`} done="Levantado" /> : null}</td> : null}
                </tr>
              ))}</tbody>
            </table>
          </div>
        ) : <Empty>No hay bloqueos con estos filtros.</Empty>}
      </div>
    </>
  );
}
