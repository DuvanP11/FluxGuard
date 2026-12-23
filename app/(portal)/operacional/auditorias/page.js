import { requireUser } from "@/lib/auth";
import { can } from "@/lib/access";
import { all } from "@/lib/db";
import { num, range } from "@/lib/format";
import { alertsList, alertCounts } from "@/lib/queries";
import { RULES, RULE_BY_ID } from "@/lib/rules";
import { PageHead, Kpi, readSp } from "@/components/ui";
import Filters, { Select, Search } from "@/components/Filters";
import { BarList } from "@/components/Charts";
import { AlertTable } from "@/components/Tables";
import Icon from "@/components/Icon";

export const metadata = { title: "Auditorías" };
const MODULES = [["cashout", "Cash Out"], ["cashin", "Cash In"], ["saldos", "Saldos"], ["compras", "Compras"], ["auditorias", "Auditoría general"], ["pagos", "Pagos"], ["bloqueos", "Bloqueos"]];

export default async function Auditorias({ searchParams }) {
  const u = await requireUser("op.auditorias");
  const t = u.tenant;
  const sp = await readSp(searchParams);
  const base = "/operacional/auditorias";
  const status = sp.status ?? "pendientes";
  const f = { module: sp.module, status: status === "todas" ? "" : status, severity: sp.severity, rule: sp.rule, q: sp.q };
  const [list, c, byRule, byMod] = await Promise.all([
    alertsList(t, f, sp.page),
    alertCounts(t),
    all("SELECT rule AS k, COUNT(*) AS n FROM alerts WHERE tenant_id = ? AND status IN ('abierta','en_revision') GROUP BY rule ORDER BY n DESC", t.id),
    all("SELECT module AS k, COUNT(*) AS n FROM alerts WHERE tenant_id = ? AND status IN ('abierta','en_revision') GROUP BY module ORDER BY n DESC", t.id),
  ]);
  const rng = range({}, t.tz, 30);
  const enRevision = (await all("SELECT COUNT(*) AS n FROM alerts WHERE tenant_id = ? AND status = 'en_revision'", t.id))[0].n;

  return (
    <>
      <PageHead crumb="Monitoreo Operacional" title="Auditorías" desc="Bandeja de alertas de todas las reglas: tómalas, ciérralas con su resolución, descártalas o bloquea la cuenta.">
        {can(u.role, "informes") ? <a className="btn" href={`/api/informes/alertas?desde=${rng.desde}&hasta=${rng.hasta}`}><Icon name="down" size={16} /> Excel de alertas (30 días)</a> : null}
      </PageHead>
      <div className="kpis">
        <Kpi tone={c.alta ? "crit" : ""} label="Pendientes de severidad alta" value={num(c.alta)} />
        <Kpi tone={c.media ? "warn" : ""} label="Pendientes de severidad media" value={num(c.media)} />
        <Kpi label="Pendientes de severidad baja" value={num(c.baja)} />
        <Kpi label="En revisión" value={num(enRevision)} note={`${num(c.pendientes)} pendientes en total`} />
        <Kpi tone="accent" label="Resueltas" value={num(c.cerradas)} note={`de ${num(c.total)} alertas`} />
      </div>
      <div className="grid g-2" style={{ marginBottom: 16 }}>
        <div className="card">
          <div className="card-head"><div><h2>Pendientes por regla</h2><div className="sub">Cantidad de alertas abiertas o en revisión</div></div></div>
          <BarList metric="n" rows={byRule.map((r) => ({ k: RULE_BY_ID[r.rule ?? r.k]?.name ?? r.k, n: Number(r.n) }))} t={t} empty="No hay alertas pendientes." />
        </div>
        <div className="card">
          <div className="card-head"><div><h2>Pendientes por módulo</h2><div className="sub">Cantidad de alertas abiertas o en revisión</div></div></div>
          <BarList metric="n" rows={byMod.map((r) => ({ k: MODULES.find((m) => m[0] === r.k)?.[1] ?? r.k, n: Number(r.n) }))} t={t} empty="No hay alertas pendientes." />
        </div>
      </div>
      <Filters base={base} sp={sp} dates={false}>
        <Select name="status" label="Estado" value={status} all={null} options={[["pendientes", "Pendientes"], ["abierta", "Abiertas"], ["en_revision", "En revisión"], ["cerrada", "Cerradas"], ["descartada", "Descartadas"], ["todas", "Todas"]]} />
        <Select name="module" label="Módulo" value={sp.module} options={MODULES} />
        <Select name="severity" label="Severidad" value={sp.severity} options={[["alta", "Alta"], ["media", "Media"], ["baja", "Baja"]]} all="Todas" />
        <Select name="rule" label="Regla" value={sp.rule} options={RULES.map((r) => [r.id, r.name])} all="Todas" />
        <Search value={sp.q} placeholder="Cuenta, titular o detalle" />
      </Filters>
      <AlertTable list={list} t={t} base={base} sp={{ ...sp, status }} canEdit={can(u.role, "op.auditorias", "edit")} />
    </>
  );
}
