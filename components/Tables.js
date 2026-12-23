// Tablas de movimientos y de alertas (servidor).
import Link from "next/link";
import { money, fmtDateTime, KIND_LABEL } from "@/lib/format";
import { RULE_BY_ID } from "@/lib/rules";
import { Empty, Pager, TxStatusBadge, SeverityBadge, AlertStatusBadge } from "./ui";
import AlertActions from "./AlertActions";

export function TxTable({ list, t, base, sp, showKind = false, showCounterparty = true }) {
  return (
    <div className="card">
      {list.rows.length ? (
        <div className="table-wrap">
          <table className="t">
            <thead><tr>
              <th>Fecha</th><th>Id</th>{showKind ? <th>Tipo</th> : null}<th>Cuenta</th><th>Canal</th>
              {showCounterparty ? <th>Contraparte</th> : null}<th>Estado</th><th className="r">Monto</th>
            </tr></thead>
            <tbody>{list.rows.map((r) => (
              <tr key={r.id}>
                <td className="muted" style={{ whiteSpace: "nowrap" }}>{fmtDateTime(r.ts, t.tz)}</td>
                <td className="mono">{r.ext_id}{r.alertas ? <span className="badge b-warn" style={{ marginLeft: 6 }} title="Tiene alertas pendientes">{r.alertas}</span> : null}</td>
                {showKind ? <td>{KIND_LABEL[r.kind] ?? r.kind}</td> : null}
                <td>{r.acc_name ?? "—"}<div className="muted">{r.acc_code}{r.acc_blocked ? " · bloqueada" : ""}</div></td>
                <td>{r.channel || r.method || "—"}{r.method && r.channel ? <div className="muted">{r.method}</div> : null}</td>
                {showCounterparty ? <td>{r.counterparty || "—"}{r.promo_code ? <div className="muted">Código {r.promo_code}</div> : null}</td> : null}
                <td><TxStatusBadge v={r.status} /></td>
                <td className="r">{money(r.amount, t)}</td>
              </tr>
            ))}</tbody>
          </table>
        </div>
      ) : <Empty />}
      <Pager base={base} sp={sp} page={list.page} pages={list.pages} total={list.total} label="movimientos" />
    </div>
  );
}

export function AlertTable({ list, t, base, sp, canEdit, compact = false }) {
  if (compact) {
    // Versión angosta para tarjetas laterales: regla, cuenta, monto y severidad.
    return list.rows.length ? (
      <div className="table-wrap">
        <table className="t">
          <thead><tr><th>Alerta</th><th className="r">Monto</th><th>Severidad</th></tr></thead>
          <tbody>{list.rows.map((r) => (
            <tr key={r.id} title={r.detail}>
              <td>{RULE_BY_ID[r.rule]?.name ?? r.rule}<div className="muted">{r.acc_name ?? "—"} · {r.acc_code}</div></td>
              <td className="r">{r.amount != null ? money(r.amount, t) : "—"}</td>
              <td><SeverityBadge v={r.severity} /></td>
            </tr>
          ))}</tbody>
        </table>
        {list.total > list.rows.length ? <div className="pager">{list.total.toLocaleString("es-CO")} alertas pendientes en total</div> : null}
      </div>
    ) : <Empty>No hay alertas pendientes.</Empty>;
  }
  return (
    <div className="card">
      {list.rows.length ? (
        <div className="table-wrap">
          <table className="t">
            <thead><tr><th>Regla</th><th>Cuenta</th><th>Detalle</th><th className="r">Monto</th><th>Severidad</th><th>Estado</th><th>Acciones</th></tr></thead>
            <tbody>{list.rows.map((r) => (
              <tr key={r.id}>
                <td>{RULE_BY_ID[r.rule]?.name ?? r.rule}<div className="muted">{fmtDateTime(r.created_at.replace(" ", "T") + "Z", t.tz)}</div></td>
                <td>{r.acc_name ?? "—"}<div className="muted">{r.acc_code}{r.acc_blocked ? " · bloqueada" : ""}</div></td>
                <td style={{ maxWidth: 320 }}>{r.detail}{r.tx_ext ? <div className="muted">Mov. {r.tx_ext} · {KIND_LABEL[r.tx_kind] ?? ""} · {fmtDateTime(r.tx_ts, t.tz)}</div> : null}
                  {r.resolution ? <div className="muted">Resolución: {r.resolution}{r.assigned ? ` (${r.assigned})` : ""}</div> : null}</td>
                <td className="r">{r.amount != null ? money(r.amount, t) : "—"}</td>
                <td><SeverityBadge v={r.severity} /></td>
                <td><AlertStatusBadge v={r.status} /></td>
                <td>{canEdit ? <AlertActions id={r.id} status={r.status} accountId={r.account_id} blocked={!!r.acc_blocked} /> : <span className="muted">Solo lectura</span>}</td>
              </tr>
            ))}</tbody>
          </table>
        </div>
      ) : <Empty>No hay alertas con estos filtros.</Empty>}
      <Pager base={base} sp={sp} page={list.page} pages={list.pages} total={list.total} label="alertas" />
    </div>
  );
}

export function AlertsLink({ href, n }) {
  return <Link className="btn" href={href}>{n ? `Revisar ${n} alertas` : "Ver alertas"}</Link>;
}
