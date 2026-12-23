// Piezas de interfaz sin estado (se renderizan en el servidor).
import Link from "next/link";

export function PageHead({ crumb, title, desc, children }) {
  return (
    <div className="page-head">
      <div>
        {crumb ? <div className="crumb">{crumb}</div> : null}
        <h1>{title}</h1>
        {desc ? <p>{desc}</p> : null}
      </div>
      {children ? <div className="actions">{children}</div> : null}
    </div>
  );
}

export function Kpi({ label, value, note, tone = "" }) {
  return (
    <div className={`card kpi ${tone}`}>
      <div className="lbl">{label}</div>
      <div className="val">{value}</div>
      {note ? <div className="note">{note}</div> : null}
    </div>
  );
}

const SEV = { alta: ["b-crit", "Alta"], media: ["b-warn", "Media"], baja: ["b-info", "Baja"] };
const AST = { abierta: ["b-crit", "Abierta"], en_revision: ["b-warn", "En revisión"], cerrada: ["b-good", "Cerrada"], descartada: ["b-mute", "Descartada"] };
const TXS = { aprobada: ["b-good", "Aprobada"], pendiente: ["b-warn", "Pendiente"], rechazada: ["b-crit", "Rechazada"], reversada: ["b-mute", "Reversada"] };
export const SeverityBadge = ({ v }) => { const [c, l] = SEV[v] ?? ["b-mute", v]; return <span className={`badge ${c}`}>{l}</span>; };
export const AlertStatusBadge = ({ v }) => { const [c, l] = AST[v] ?? ["b-mute", v]; return <span className={`badge ${c}`}>{l}</span>; };
export const TxStatusBadge = ({ v }) => { const [c, l] = TXS[v] ?? ["b-mute", v]; return <span className={`badge ${c}`}>{l}</span>; };

export function Empty({ children = "No hay datos para mostrar con estos filtros." }) {
  return <div className="empty">{children}</div>;
}

/** Paginación con enlaces que conservan los filtros de la URL. */
export function Pager({ base, sp, page, pages, total, label = "registros" }) {
  const href = (p) => {
    const q = new URLSearchParams(Object.entries(sp || {}).filter(([k, v]) => v && k !== "page"));
    if (p > 1) q.set("page", String(p));
    const s = q.toString();
    return s ? `${base}?${s}` : base;
  };
  return (
    <div className="pager">
      <span>{Number(total).toLocaleString("es-CO")} {label}</span>
      <div className="right">
        {page > 1 ? <Link className="btn btn-sm" href={href(page - 1)}>Anterior</Link> : <span className="btn btn-sm" aria-disabled="true" style={{ opacity: .45 }}>Anterior</span>}
        <span style={{ alignSelf: "center" }}>Página {page} de {pages}</span>
        {page < pages ? <Link className="btn btn-sm" href={href(page + 1)}>Siguiente</Link> : <span className="btn btn-sm" aria-disabled="true" style={{ opacity: .45 }}>Siguiente</span>}
      </div>
    </div>
  );
}

/** Convierte los searchParams (Promise en Next 15) a un objeto de textos simples. */
export async function readSp(searchParams) {
  const sp = (await searchParams) || {};
  return Object.fromEntries(Object.entries(sp).map(([k, v]) => [k, String(Array.isArray(v) ? v[0] : v ?? "").slice(0, 200)]));
}
