import { requireUser } from "@/lib/auth";
import { REPORT_GROUPS, REPORTS } from "@/lib/reports";
import { addDays, todayLocal } from "@/lib/format";
import { PageHead } from "@/components/ui";
import Icon from "@/components/Icon";

export const metadata = { title: "Automatización de Informes" };

export default async function Informes() {
  const u = await requireUser("informes");
  const t = u.tenant;
  const hoy = todayLocal(t.tz);
  const [y, m] = hoy.split("-").map(Number);
  const mesDesde = `${y}-${String(m).padStart(2, "0")}-01`;
  const prevQ = Math.floor((m - 1) / 3) || 4;
  const prevY = prevQ === 4 && m <= 3 ? y - 1 : y;
  return (
    <>
      <PageHead crumb="Automatización de Informes" title="Centro de informes"
        desc="Cada informe se arma con los datos de tu empresa y se descarga en Excel, con portada, filtros y formato listo para enviar." />
      <div className="stack">
        {REPORT_GROUPS.map((g) => (
          <section key={g.id} className="card">
            <div className="card-head"><div><h2>{g.title}</h2><div className="sub">{g.desc}</div></div></div>
            <div style={{ padding: "12px 20px 18px", display: "flex", flexDirection: "column", gap: 12 }}>
              {g.reports.map((id) => {
                const r = REPORTS[id];
                return (
                  <form key={id} method="get" action={`/api/informes/${id}`} className="filters" style={{ padding: "12px 14px", margin: 0, background: "var(--soft)", borderRadius: 12 }}>
                    <div style={{ flex: "1 1 260px" }}>
                      <b>{r.name}</b>
                      <div className="sub" style={{ color: "var(--text-2)", fontSize: 12.5 }}>{r.desc}</div>
                    </div>
                    {r.period === "rango" ? (
                      <>
                        <div className="field"><label htmlFor={`${id}-d`}>Desde</label><input id={`${id}-d`} className="input" type="date" name="desde" defaultValue={id.includes("factur") ? mesDesde : addDays(hoy, -29)} max={hoy} /></div>
                        <div className="field"><label htmlFor={`${id}-h`}>Hasta</label><input id={`${id}-h`} className="input" type="date" name="hasta" defaultValue={hoy} max={hoy} /></div>
                      </>
                    ) : null}
                    {r.period === "trimestre" ? (
                      <>
                        <div className="field"><label htmlFor={`${id}-y`}>Año</label><input id={`${id}-y`} className="input" type="number" name="anio" min="2020" max={y} defaultValue={prevY} style={{ width: 96 }} /></div>
                        <div className="field"><label htmlFor={`${id}-q`}>Trimestre</label>
                          <select id={`${id}-q`} className="input" name="trimestre" defaultValue={String(prevQ)}>
                            {[1, 2, 3, 4].map((q) => <option key={q} value={q}>T{q}</option>)}
                          </select></div>
                      </>
                    ) : null}
                    {r.period === "corte" ? <div className="muted" style={{ fontSize: 12.5, alignSelf: "center" }}>Corte al momento de descargar</div> : null}
                    <button className="btn btn-dark" type="submit"><Icon name="down" size={16} /> Descargar Excel</button>
                  </form>
                );
              })}
            </div>
          </section>
        ))}
      </div>
    </>
  );
}
