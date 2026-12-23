import Link from "next/link";
import { requireUser } from "@/lib/auth";
import { can } from "@/lib/access";
import { money, num, range } from "@/lib/format";
import { accountsList, balancesSummary, alertCounts, alertsList, txList } from "@/lib/queries";
import { ruleParams } from "@/lib/rules";
import { PageHead, Kpi, Pager, Empty, readSp } from "@/components/ui";
import Filters, { Select, Search } from "@/components/Filters";
import { BarList } from "@/components/Charts";
import { AlertTable, TxTable } from "@/components/Tables";
import Icon from "@/components/Icon";

export const metadata = { title: "Saldos" };
const KINDS = [["cliente", "Cliente"], ["comercio", "Comercio"], ["corporativo", "Corporativo"], ["interna", "Interna"]];

export default async function Saldos({ searchParams }) {
  const u = await requireUser("tx.saldos");
  const t = u.tenant;
  const sp = await readSp(searchParams);
  const p = ruleParams(t);
  const base = "/transaccional/saldos";
  const rng = range({}, t.tz, 30);
  const [sum, list, al, alerts, ajustes] = await Promise.all([
    balancesSummary(t, p.saldo_umbral),
    accountsList(t, { kind: sp.kind, over: sp.over === "1", blocked: sp.blocked === "1", q: sp.q, umbral: p.saldo_umbral }, sp.page),
    alertCounts(t, "saldos"),
    alertsList(t, { module: "saldos", status: "pendientes" }, 1),
    txList(t, rng, { kind: "ajuste" }, 1),
  ]);

  return (
    <>
      <PageHead crumb="Monitoreo Transaccional" title="Saldos" desc="Saldo de cada cuenta, cuentas sobre su umbral y ajustes manuales que crean dinero.">
        {can(u.role, "informes") ? <a className="btn" href="/api/informes/saldos_billetera"><Icon name="down" size={16} /> Confirmación de saldos</a> : null}
        {can(u.role, "op.auditorias") ? <Link className="btn btn-dark" href="/operacional/auditorias?module=saldos&status=pendientes">Auditar alertas ({num(al.pendientes)})</Link> : null}
      </PageHead>
      <div className="kpis">
        <Kpi tone="accent" label="Saldo total" value={money(sum.total, t)} note={`${num(sum.cuentas)} cuentas`} />
        <Kpi tone={sum.sobre ? "warn" : ""} label="Sobre el umbral" value={num(sum.sobre)} note={`Umbral general ${money(p.saldo_umbral, t)}`} />
        <Kpi label="Cuentas bloqueadas" value={num(sum.bloqueadas)} />
        <Kpi tone={al.alta ? "crit" : ""} label="Alertas pendientes" value={num(al.pendientes)} note={`${num(al.alta)} de creación de dinero u otras altas`} />
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>Saldo por tipo de cuenta</h2><div className="sub">Total al momento</div></div></div>
          <BarList rows={sum.byKind.map((k) => ({ ...k, k: KINDS.find((x) => x[0] === k.k)?.[1] ?? k.k }))} t={t} />
        </div>
        <div className="card">
          <div className="card-head"><div><h2>Alertas de saldos</h2><div className="sub">Creación de dinero y saldos sobre el umbral</div></div></div>
          <div style={{ marginTop: 8 }}><AlertTable list={{ ...alerts, rows: alerts.rows.slice(0, 5) }} t={t} base={base} sp={sp} compact /></div>
        </div>
      </div>
      <Filters base={base} sp={sp} dates={false}>
        <Select name="kind" label="Tipo de cuenta" value={sp.kind} options={KINDS} />
        <Select name="over" label="Umbral" value={sp.over} options={[["1", "Solo sobre el umbral"]]} all="Todas" />
        <Select name="blocked" label="Bloqueo" value={sp.blocked} options={[["1", "Solo bloqueadas"]]} all="Todas" />
        <Search value={sp.q} placeholder="Código o titular" />
      </Filters>
      <div className="card" style={{ marginBottom: 16 }}>
        {list.rows.length ? (
          <div className="table-wrap">
            <table className="t">
              <thead><tr><th>Cuenta</th><th>Titular</th><th>Tipo</th><th className="r">Umbral</th><th className="r">Saldo</th><th>Estado</th></tr></thead>
              <tbody>{list.rows.map((a) => (
                <tr key={a.id}>
                  <td className="mono">{a.code}</td><td>{a.name}</td><td>{KINDS.find((x) => x[0] === a.kind)?.[1] ?? a.kind}</td>
                  <td className="r muted">{money(a.threshold ?? p.saldo_umbral, t)}{a.threshold == null ? " (general)" : ""}</td>
                  <td className="r">{money(a.balance, t)}</td>
                  <td>{a.blocked ? <span className="badge b-crit">Bloqueada</span> : a.sobre ? <span className="badge b-warn">Sobre el umbral</span> : <span className="badge b-good">Normal</span>}</td>
                </tr>
              ))}</tbody>
            </table>
          </div>
        ) : <Empty />}
        <Pager base={base} sp={sp} page={list.page} pages={list.pages} total={list.total} label="cuentas" />
      </div>
      <h2 style={{ fontSize: 16, margin: "6px 0 4px" }}>Ajustes manuales de saldo (últimos 30 días)</h2>
      <p style={{ margin: "0 0 10px", color: "var(--text-2)", fontSize: 13 }}>Un ajuste positivo sin referencia genera una alerta de creación de dinero.</p>
      <TxTable list={ajustes} t={t} base={base} sp={{}} />
    </>
  );
}
