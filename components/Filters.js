// Barra de filtros: un formulario GET (funciona sin JavaScript). Rango de fechas con accesos rápidos
// y campos extra que cada módulo pasa como hijos. Va en una sola fila encima de los gráficos.
import Link from "next/link";
import { addDays, todayLocal } from "@/lib/format";

export default function Filters({ base, sp = {}, rng, tz = -300, dates = true, children, keep = [] }) {
  const hoy = todayLocal(tz);
  const quick = [[7, "7 días"], [30, "30 días"], [90, "90 días"]];
  const qhref = (days) => {
    const q = new URLSearchParams(Object.entries(sp).filter(([k, v]) => v && !["desde", "hasta", "page"].includes(k)));
    q.set("desde", addDays(hoy, -(days - 1)));
    q.set("hasta", hoy);
    return `${base}?${q}`;
  };
  const activeDays = rng && rng.hasta === hoy ? Math.round((new Date(rng.hasta) - new Date(rng.desde)) / 86400000) + 1 : 0;
  return (
    <form className="card filters" method="get" action={base}>
      {keep.map((k) => (sp[k] ? <input key={k} type="hidden" name={k} value={sp[k]} /> : null))}
      {dates && rng ? (
        <>
          <div className="field">
            <label htmlFor="f-desde">Desde</label>
            <input id="f-desde" className="input" type="date" name="desde" defaultValue={rng.desde} max={hoy} />
          </div>
          <div className="field">
            <label htmlFor="f-hasta">Hasta</label>
            <input id="f-hasta" className="input" type="date" name="hasta" defaultValue={rng.hasta} max={hoy} />
          </div>
          <div className="field">
            <span className="lbl-sm">Rápido</span>
            <div className="quick">
              {quick.map(([d, l]) => <Link key={d} className={`chip${activeDays === d ? " on" : ""}`} href={qhref(d)}>{l}</Link>)}
            </div>
          </div>
        </>
      ) : null}
      {children}
      <div className="field" style={{ marginLeft: "auto" }}>
        <span className="lbl-sm">&nbsp;</span>
        <div style={{ display: "flex", gap: 8 }}>
          <Link className="btn" href={base}>Limpiar</Link>
          <button className="btn btn-dark" type="submit">Aplicar</button>
        </div>
      </div>
    </form>
  );
}

export function Select({ name, label, value, options, all = "Todos" }) {
  return (
    <div className="field">
      <label htmlFor={`f-${name}`}>{label}</label>
      <select id={`f-${name}`} className="input" name={name} defaultValue={value || ""}>
        {all ? <option value="">{all}</option> : null}
        {options.map((o) => (Array.isArray(o) ? <option key={o[0]} value={o[0]}>{o[1]}</option> : <option key={o} value={o}>{o}</option>))}
      </select>
    </div>
  );
}

export function Search({ value, placeholder = "Buscar…" }) {
  return (
    <div className="field" style={{ minWidth: 220 }}>
      <label htmlFor="f-q">Buscar</label>
      <input id="f-q" className="input" type="search" name="q" defaultValue={value || ""} placeholder={placeholder} maxLength={80} />
    </div>
  );
}
