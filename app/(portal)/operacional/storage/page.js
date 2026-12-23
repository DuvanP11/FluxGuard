import { requireUser } from "@/lib/auth";
import { can } from "@/lib/access";
import { all, one } from "@/lib/db";
import { money, num, range, daysBetween, fmtDay, todayLocal } from "@/lib/format";
import { PageHead, Kpi, Empty, readSp } from "@/components/ui";
import Filters, { Select } from "@/components/Filters";
import { BarList, TrendCard } from "@/components/Charts";
import { ActionForm, ActionButton, Field } from "@/components/Forms";
import { addStorageAction, deleteStorageAction } from "@/app/actions/storage";
import Icon from "@/components/Icon";

export const metadata = { title: "Storage" };

export default async function Storage({ searchParams }) {
  const u = await requireUser("op.storage");
  const t = u.tenant;
  const sp = await readSp(searchParams);
  const rng = range(sp, t.tz);
  const base = "/operacional/storage";
  const accF = sp.account ? " AND s.account_id = ?" : "";
  const args = [t.id, rng.desde, rng.hasta, ...(sp.account ? [Number(sp.account)] : [])];
  const [tot, daily, byClient, byWh, rows, clients] = await Promise.all([
    one(`SELECT COUNT(*) AS n, COALESCE(SUM(units), 0) AS ud, COALESCE(SUM(units * rate), 0) AS valor, COUNT(DISTINCT account_id) AS clientes
           FROM storage_records s WHERE tenant_id = ? AND day BETWEEN ? AND ?${accF}`, ...args),
    all(`SELECT day AS d, SUM(units) AS n, SUM(units * rate) AS total FROM storage_records s WHERE tenant_id = ? AND day BETWEEN ? AND ?${accF} GROUP BY day`, ...args),
    all(`SELECT a.name AS k, SUM(s.units) AS n, SUM(s.units * s.rate) AS total FROM storage_records s JOIN accounts a ON a.id = s.account_id
          WHERE s.tenant_id = ? AND s.day BETWEEN ? AND ?${accF} GROUP BY a.id ORDER BY total DESC LIMIT 8`, ...args),
    all(`SELECT warehouse AS k, SUM(units) AS n, SUM(units * rate) AS total FROM storage_records s WHERE tenant_id = ? AND day BETWEEN ? AND ?${accF} GROUP BY warehouse ORDER BY total DESC`, ...args),
    all(`SELECT s.*, a.code, a.name FROM storage_records s JOIN accounts a ON a.id = s.account_id
          WHERE s.tenant_id = ? AND s.day BETWEEN ? AND ?${accF} ORDER BY s.day DESC, s.id DESC LIMIT 40`, ...args),
    all("SELECT id, code, name FROM accounts WHERE tenant_id = ? AND kind IN ('corporativo','comercio') ORDER BY kind DESC, name", t.id),
  ]);
  const m = new Map(daily.map((r) => [r.d, r]));
  const series = daysBetween(rng.desde, rng.hasta).map((d) => ({ d, n: Number(m.get(d)?.n ?? 0), total: Number(m.get(d)?.total ?? 0) }));
  const ultimo = rows[0]?.day;
  const enBodega = ultimo ? await one(`SELECT COALESCE(SUM(units), 0) AS u FROM storage_records s WHERE tenant_id = ? AND day = ?${accF}`, t.id, ultimo, ...(sp.account ? [Number(sp.account)] : [])) : { u: 0 };
  const edit = can(u.role, "op.storage", "edit");
  const num2 = (r) => r.map((x) => ({ k: x.k, n: Number(x.n), total: Number(x.total) }));

  return (
    <>
      <PageHead crumb="Monitoreo Operacional" title="Storage" desc="Unidades almacenadas por cliente y bodega, y el valor a facturar por almacenamiento.">
        {can(u.role, "informes") ? <a className="btn" href={`/api/informes/storage_facturacion?desde=${rng.desde}&hasta=${rng.hasta}`}><Icon name="down" size={16} /> Facturación de almacenamiento</a> : null}
      </PageHead>
      <Filters base={base} sp={sp} rng={rng} tz={t.tz}>
        <Select name="account" label="Cliente" value={sp.account} options={clients.map((c) => [String(c.id), c.name])} />
      </Filters>
      <div className="kpis">
        <Kpi tone="accent" label="Valor a facturar" value={money(tot.valor, t)} note="Unidades-día × tarifa" />
        <Kpi label="Unidades en bodega" value={num(enBodega.u)} note={ultimo ? `Último registro ${fmtDay(ultimo)}` : "Sin registros"} />
        <Kpi label="Unidades-día" value={num(tot.ud)} note={`${num(tot.n)} registros`} />
        <Kpi label="Clientes con mercancía" value={num(tot.clientes)} />
      </div>
      <div className="grid g-21" style={{ marginBottom: 16 }}>
        <TrendCard title="Valor de almacenamiento por día" sub="Unidades × tarifa del día" data={series} t={t} countLabel="Unidades" valueLabel="Valor" />
        <div className="card">
          <div className="card-head"><div><h2>Por cliente</h2><div className="sub">Valor del periodo</div></div></div>
          <BarList rows={num2(byClient)} t={t} />
        </div>
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>Por bodega</h2><div className="sub">Valor del periodo</div></div></div>
          <BarList rows={num2(byWh)} t={t} />
        </div>
        <div className="card card-pad">
          <h2>Registrar almacenamiento</h2>
          <div className="sub" style={{ marginBottom: 12 }}>Un registro por cliente, bodega y día.</div>
          {edit ? (
            <ActionForm action={addStorageAction} submit="Registrar">
              <Field label="Día" name="day" type="date" defaultValue={todayLocal(t.tz)} max={todayLocal(t.tz)} required />
              <Field label="Cliente" name="account">
                <select id="in-account" name="account" className="input" required defaultValue="">
                  <option value="" disabled>Elige…</option>
                  {clients.map((c) => <option key={c.id} value={c.id}>{c.name} ({c.code})</option>)}
                </select>
              </Field>
              <Field label="Bodega" name="warehouse" placeholder="Principal" maxLength={60} />
              <Field label="Unidades" name="units" type="number" min="0" step="1" required />
              <Field label="Volumen (m³)" name="volume" inputMode="decimal" placeholder="0" />
              <Field label={`Tarifa por unidad-día (${t.currency})`} name="rate" inputMode="decimal" required />
              <Field label="Notas" name="notes" maxLength={300} />
            </ActionForm>
          ) : <p className="muted">Tu rol solo puede consultar.</p>}
        </div>
      </div>
      <div className="card">
        <div className="card-head"><div><h2>Registros</h2><div className="sub">Los 40 más recientes del periodo (todos en el Excel de facturación)</div></div></div>
        {rows.length ? (
          <div className="table-wrap" style={{ marginTop: 10 }}>
            <table className="t">
              <thead><tr><th>Día</th><th>Cliente</th><th>Bodega</th><th className="r">Unidades</th><th className="r">m³</th><th className="r">Tarifa</th><th className="r">Valor</th><th>Registró</th>{edit ? <th /> : null}</tr></thead>
              <tbody>{rows.map((r) => (
                <tr key={r.id}>
                  <td>{fmtDay(r.day)}</td><td>{r.name}<div className="muted">{r.code}</div></td><td>{r.warehouse}</td>
                  <td className="r">{num(r.units)}</td><td className="r">{Number(r.volume_m3).toLocaleString("es-CO")}</td>
                  <td className="r">{money(r.rate, t)}</td><td className="r">{money(r.units * r.rate, t)}</td>
                  <td className="muted">{r.created_by}{r.notes ? <div>{r.notes}</div> : null}</td>
                  {edit ? <td><ActionButton action={deleteStorageAction} args={[r.id]} label="Borrar" confirm="¿Borrar este registro?" done="Borrado" /></td> : null}
                </tr>
              ))}</tbody>
            </table>
          </div>
        ) : <Empty>No hay registros de almacenamiento en el periodo.</Empty>}
      </div>
    </>
  );
}
