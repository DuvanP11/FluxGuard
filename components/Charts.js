// Gráficos del servidor: barras horizontales (magnitud por categoría, un solo color, valor rotulado) y la
// tarjeta de tendencia con su tabla de datos desplegable.
import TrendChart from "./TrendChart";
import { money, num, fmtDay } from "@/lib/format";

export function BarList({ rows, t, metric = "total", empty = "Sin datos en el periodo." }) {
  if (!rows?.length) return <div className="empty">{empty}</div>;
  const max = Math.max(1, ...rows.map((r) => r[metric]));
  const show = (v) => (metric === "total" ? money(v, t) : num(v));
  return (
    <div className="bars" role="list">
      {rows.map((r) => (
        <div className="bar-row" role="listitem" key={r.k} title={`${r.k}: ${show(r[metric])} · ${num(r.n)} movimientos`}>
          <span className="k">{r.k}</span>
          <span className="track"><span className="fill" style={{ display: "block", width: `${(100 * r[metric]) / max}%` }} /></span>
          <span className="v">{show(r[metric])}{metric === "total" ? <small>{num(r.n)}</small> : null}</span>
        </div>
      ))}
    </div>
  );
}

export function TrendCard({ title, sub, data, t, metric = "total", countLabel = "Movimientos", valueLabel = "Monto aprobado" }) {
  return (
    <div className="card">
      <div className="card-head"><div><h2>{title}</h2>{sub ? <div className="sub">{sub}</div> : null}</div></div>
      <TrendChart data={data} metric={metric} currency={t.currency} decimals={t.decimals} label={title} countLabel={countLabel.toLowerCase()} />
      <details className="data-table">
        <summary>Ver datos en tabla</summary>
        <div className="table-wrap" style={{ maxHeight: 260, overflowY: "auto", padding: "0 20px 14px" }}>
          <table className="t">
            <thead><tr><th>Día</th><th className="r">{countLabel}</th><th className="r">{valueLabel}</th></tr></thead>
            <tbody>{data.map((d) => <tr key={d.d}><td>{fmtDay(d.d)}</td><td className="r">{num(d.n)}</td><td className="r">{money(d.total, t)}</td></tr>)}</tbody>
          </table>
        </div>
      </details>
    </div>
  );
}
