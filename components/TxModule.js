// Página tipo de Monitoreo Transaccional (Cash Out, Cash In, Control de compras): indicadores, tendencia,
// desgloses, alertas del módulo y la tabla de movimientos filtrable.
import Link from "next/link";
import { money, num, pct, range, STATUS_LABEL } from "@/lib/format";
import { txSummary, txDaily, txBy, txList, alertsList, alertCounts } from "@/lib/queries";
import { can } from "@/lib/access";
import { PageHead, Kpi } from "./ui";
import Filters, { Select, Search } from "./Filters";
import { BarList, TrendCard } from "./Charts";
import { TxTable, AlertTable } from "./Tables";
import Icon from "./Icon";

export default async function TxModule({ u, sp, cfg }) {
  const t = u.tenant;
  const rng = range(sp, t.tz);
  const f = { kind: cfg.kind, status: sp.status, channel: sp.channel, q: sp.q };
  const base = cfg.base;
  const [sum, daily, b1, b2, list, al, alerts, channels] = await Promise.all([
    txSummary(t, rng, { ...f, status: undefined }),
    txDaily(t, rng, f),
    txBy(t, rng, { ...f, status: undefined }, cfg.breakdowns[0].field),
    txBy(t, rng, { ...f, status: undefined }, cfg.breakdowns[1].field),
    txList(t, rng, f, sp.page),
    alertCounts(t, cfg.alertModule),
    alertsList(t, { module: cfg.alertModule, status: "pendientes" }, 1),
    txBy(t, rng, { kind: cfg.kind }, "channel", 30),
  ]);
  const label = (rows, field) => (field === "status" ? rows.map((r) => ({ ...r, k: STATUS_LABEL[r.k] ?? r.k })) : rows);
  const informe = cfg.report ? `/api/informes/${cfg.report}?desde=${rng.desde}&hasta=${rng.hasta}` : null;

  return (
    <>
      <PageHead crumb="Monitoreo Transaccional" title={cfg.title} desc={cfg.desc}>
        {informe && can(u.role, "informes") ? <a className="btn" href={informe}><Icon name="down" size={16} /> Excel del periodo</a> : null}
        {can(u.role, "op.auditorias") ? <Link className="btn btn-dark" href={`/operacional/auditorias?module=${cfg.alertModule}&status=pendientes`}>Auditar alertas ({num(al.pendientes)})</Link> : null}
      </PageHead>
      <Filters base={base} sp={sp} rng={rng} tz={t.tz}>
        <Select name="status" label="Estado" value={sp.status} options={[["aprobada", "Aprobada"], ["pendiente", "Pendiente"], ["rechazada", "Rechazada"], ["reversada", "Reversada"]]} />
        <Select name="channel" label="Canal" value={sp.channel} options={channels.filter((c) => c.k !== "Otros" && c.k !== "Sin dato").map((c) => c.k)} />
        <Search value={sp.q} placeholder="Id, cuenta, titular, referencia" />
      </Filters>
      <div className="kpis">
        <Kpi tone="accent" label={cfg.totalLabel} value={money(sum.total, t)} note={`${num(sum.aprobadas)} aprobados`} />
        <Kpi label="Ticket promedio" value={money(sum.promedio, t)} note={`${num(sum.cuentas)} cuentas`} />
        <Kpi tone={sum.pendientes ? "warn" : ""} label="Pendientes" value={num(sum.pendientes)} note={money(sum.monto_pendiente, t)} />
        <Kpi label="Rechazados" value={num(sum.rechazadas)} note={`${pct(sum.rechazadas, sum.n)} del total`} />
        <Kpi tone={al.alta ? "crit" : ""} label="Alertas pendientes" value={num(al.pendientes)} note={`${num(al.alta)} altas · ${num(al.media)} medias`} />
      </div>
      <div className="grid g-21" style={{ marginBottom: 16 }}>
        <TrendCard title={cfg.trendTitle} sub="Monto aprobado por día" data={daily} t={t} />
        <div className="card">
          <div className="card-head"><div><h2>{cfg.breakdowns[0].title}</h2><div className="sub">Monto total del periodo</div></div></div>
          <BarList rows={label(b1, cfg.breakdowns[0].field)} t={t} />
        </div>
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>{cfg.breakdowns[1].title}</h2><div className="sub">Monto total del periodo</div></div></div>
          <BarList rows={label(b2, cfg.breakdowns[1].field)} t={t} />
        </div>
        <div className="card">
          <div className="card-head"><div><h2>Alertas del módulo</h2><div className="sub">Pendientes de revisión</div></div></div>
          <div style={{ marginTop: 8 }}><AlertTable list={{ ...alerts, rows: alerts.rows.slice(0, 6) }} t={t} compact /></div>
        </div>
      </div>
      <h2 style={{ fontSize: 16, margin: "6px 0 10px" }}>Movimientos</h2>
      <TxTable list={list} t={t} base={base} sp={sp} showCounterparty={cfg.counterparty !== false} />
    </>
  );
}
