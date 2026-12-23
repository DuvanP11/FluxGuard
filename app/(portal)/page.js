import Link from "next/link";
import { redirect } from "next/navigation";
import { requireUser } from "@/lib/auth";
import { navFor } from "@/lib/access";
import { all } from "@/lib/db";
import { money, num, range, fmtDateTime } from "@/lib/format";
import { txSummary, alertCounts } from "@/lib/queries";
import { RULE_BY_ID } from "@/lib/rules";
import { Kpi, SeverityBadge } from "@/components/ui";
import Icon from "@/components/Icon";

export const metadata = { title: "Inicio" };

const MOD_STYLE = {
  transaccional: { grad: "linear-gradient(135deg,#14bff4,#5d63f6)", sub: "Cash out, cash in, saldos y compras" },
  operacional: { grad: "linear-gradient(135deg,#5d63f6,#8a2cf6)", sub: "Storage, auditorías, pagos y bloqueos" },
  informes: { grad: "linear-gradient(135deg,#0deacb,#14bff4)", sub: "Excel contables, tesoreros y regulatorios" },
  admin: { grad: "linear-gradient(135deg,#0b0a3d,#4f46e5)", sub: "Usuarios, datos, reglas y seguridad" },
};
const ALERT_MOD = { "/transaccional/cash-out": "cashout", "/transaccional/cash-in": "cashin", "/transaccional/saldos": "saldos", "/transaccional/compras": "compras", "/operacional/pagos": "pagos", "/operacional/bloqueos": "bloqueos" };

export default async function Home({ searchParams }) {
  const u = await requireUser();
  if (u.role === "plataforma") redirect("/plataforma");
  const t = u.tenant;
  const sp = (await searchParams) || {};
  const hoy = range({}, t.tz, 1);
  const mes = range({}, t.tz, 30);
  const [inHoy, outHoy, al] = await Promise.all([txSummary(t, hoy, { kind: "cash_in" }), txSummary(t, hoy, { kind: "cash_out" }), alertCounts(t)]);
  const byMod = Object.fromEntries((await all("SELECT module, COUNT(*) AS n FROM alerts WHERE tenant_id = ? AND status IN ('abierta','en_revision') GROUP BY module", t.id)).map((r) => [r.module, Number(r.n)]));
  const recientes = await all(
    `SELECT x.id, x.rule, x.severity, x.amount, x.created_at, a.code, a.name FROM alerts x LEFT JOIN accounts a ON a.id = x.account_id
      WHERE x.tenant_id = ? AND x.status = 'abierta' AND x.severity = 'alta' ORDER BY x.created_at DESC, x.id DESC LIMIT 6`, t.id,
  );
  const movMes = await txSummary(t, mes, {});
  const nav = navFor(u.role);

  return (
    <>
      {sp["sin-permiso"] ? <div className="notice err">No tienes permiso para abrir ese módulo.</div> : null}
      <section className="hero">
        <h1>Hola, {u.name.split(" ")[0]}</h1>
        <p>Así va el monitoreo de {t.name} hoy. Revisa las alertas pendientes y entra al módulo que necesites.</p>
      </section>
      <div className="kpis">
        <Kpi tone="accent" label="Cash in de hoy" value={money(inHoy.total, t)} note={`${num(inHoy.aprobadas)} aprobados`} />
        <Kpi tone="accent" label="Cash out de hoy" value={money(outHoy.total, t)} note={`${num(outHoy.pendientes)} pendientes`} />
        <Kpi tone={al.alta ? "crit" : ""} label="Alertas pendientes" value={num(al.pendientes)} note={`${num(al.alta)} de severidad alta`} />
        <Kpi label="Movimientos (30 días)" value={num(movMes.n)} note={`${num(movMes.cuentas)} cuentas activas`} />
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        {nav.filter((g) => MOD_STYLE[g.id]).map((g) => (
          <div className="card mod-card" key={g.id}>
            <div className="mod-top">
              <div className="mod-ico" style={{ background: MOD_STYLE[g.id].grad }}><Icon name={g.icon} /></div>
              <div><h2>{g.title}</h2><div className="sub">{MOD_STYLE[g.id].sub}</div></div>
            </div>
            <div className="mod-links">
              {g.items.map((i) => {
                const n = byMod[ALERT_MOD[i.href]];
                return <Link key={i.href} href={i.href}>{i.label}<span className="n">{n ? `${num(n)} alertas` : "›"}</span></Link>;
              })}
            </div>
          </div>
        ))}
      </div>
      <div className="card">
        <div className="card-head"><div><h2>Alertas de severidad alta sin revisar</h2><div className="sub">Las más recientes</div></div>
          {nav.some((g) => g.items.some((i) => i.mod === "op.auditorias")) ? <Link className="btn btn-sm right" href="/operacional/auditorias?status=pendientes&severity=alta">Ver todas</Link> : null}</div>
        {recientes.length ? (
          <div className="table-wrap" style={{ marginTop: 10 }}>
            <table className="t">
              <thead><tr><th>Regla</th><th>Cuenta</th><th className="r">Monto</th><th>Severidad</th><th>Creada</th></tr></thead>
              <tbody>{recientes.map((r) => (
                <tr key={r.id}><td>{RULE_BY_ID[r.rule]?.name ?? r.rule}</td><td>{r.name ?? "—"} <span className="muted">{r.code}</span></td>
                  <td className="r">{r.amount != null ? money(r.amount, t) : "—"}</td><td><SeverityBadge v={r.severity} /></td><td className="muted">{fmtDateTime(r.created_at.replace(" ", "T") + "Z", t.tz)}</td></tr>
              ))}</tbody>
            </table>
          </div>
        ) : <div className="empty">No hay alertas altas pendientes. Todo en orden.</div>}
      </div>
    </>
  );
}
