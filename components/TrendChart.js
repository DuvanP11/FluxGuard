"use client";
// Tendencia diaria: una sola serie (área + línea de 2px en índigo Fluxa) con cruz y tooltip al pasar el mouse.
// Un eje, rejilla discreta, etiquetas en tinta de texto. Debajo va la tabla de datos (accesibilidad).
import { useMemo, useRef, useState } from "react";

const W = 760, H = 230, L = 62, R = 14, T = 12, B = 30;

export default function TrendChart({ data, metric = "total", currency = "COP", decimals = 0, label = "Monto aprobado", countLabel = "movimientos" }) {
  const [hover, setHover] = useState(null);
  const box = useRef(null);
  const isMoney = metric === "total";
  const fmt = useMemo(() => {
    const div = 10 ** decimals;
    const full = new Intl.NumberFormat("es-CO", isMoney ? { style: "currency", currency, maximumFractionDigits: decimals } : {});
    const short = new Intl.NumberFormat("es-CO", { notation: "compact", maximumFractionDigits: 1 });
    return { full: (v) => full.format(isMoney ? v / div : v), short: (v) => short.format(isMoney ? v / div : v) };
  }, [currency, decimals, isMoney]);

  const vals = data.map((d) => d[metric]);
  const max = Math.max(1, ...vals);
  const step = niceStep(max / 4);
  const top = Math.ceil(max / step) * step;
  const x = (i) => L + (data.length <= 1 ? 0 : (i * (W - L - R)) / (data.length - 1));
  const y = (v) => T + (H - T - B) * (1 - v / top);
  const line = data.map((d, i) => `${i ? "L" : "M"}${x(i).toFixed(1)},${y(d[metric]).toFixed(1)}`).join("");
  const area = data.length ? `${line}L${x(data.length - 1).toFixed(1)},${y(0)}L${x(0).toFixed(1)},${y(0)}Z` : "";
  const ticks = []; for (let v = 0; v <= top + 1e-9; v += step) ticks.push(v);
  const every = Math.max(1, Math.ceil(data.length / 8));
  // Una fecha cada `every` días; la última siempre, y la anterior se omite si quedaría pegada a ella.
  const last = data.length - 1;
  const showTick = (i) => i === last || (i % every === 0 && last - i >= every / 2);

  function onMove(e) {
    const r = box.current.getBoundingClientRect();
    const px = ((e.clientX - r.left) / r.width) * W;
    const i = Math.round(((px - L) / (W - L - R)) * (data.length - 1));
    setHover(Math.max(0, Math.min(data.length - 1, i)));
  }
  const hd = hover != null ? data[hover] : null;
  const dd = (s) => { const [, m, d] = s.split("-"); return `${d}/${m}`; };

  return (
    <div className="chart" onMouseLeave={() => setHover(null)}>
      <svg ref={box} viewBox={`0 0 ${W} ${H}`} role="img" aria-label={`${label} por día`} onMouseMove={onMove}>
        <defs>
          <linearGradient id="fgArea" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0" stopColor="#4f46e5" stopOpacity=".22" />
            <stop offset="1" stopColor="#4f46e5" stopOpacity="0" />
          </linearGradient>
        </defs>
        <g className="axis">
          {ticks.map((v) => (
            <g key={v}>
              <line className="grid-line" x1={L} x2={W - R} y1={y(v)} y2={y(v)} />
              <text x={L - 8} y={y(v) + 4} textAnchor="end">{fmt.short(v)}</text>
            </g>
          ))}
          {data.map((d, i) => (showTick(i) ? <text key={d.d} x={x(i)} y={H - 8} textAnchor="middle">{dd(d.d)}</text> : null))}
        </g>
        <path className="series-area" d={area} />
        <path className="series-line" d={line} />
        {hd ? (
          <g>
            <line className="cross" x1={x(hover)} x2={x(hover)} y1={T} y2={y(0)} />
            <circle className="dot" cx={x(hover)} cy={y(hd[metric])} r="5" />
          </g>
        ) : null}
        <rect x={L} y={T} width={W - L - R} height={H - T - B} fill="transparent" />
      </svg>
      {hd ? (
        <div className="tip" style={{ left: `${(x(hover) / W) * 100}%`, top: `${(y(hd[metric]) / H) * 100}%` }}>
          {dd(hd.d)}<b>{fmt.full(hd[metric])}</b>{isMoney ? `${hd.n.toLocaleString("es-CO")} ${countLabel}` : null}
        </div>
      ) : null}
    </div>
  );
}

function niceStep(raw) {
  const p = 10 ** Math.floor(Math.log10(Math.max(raw, 1e-9)));
  const n = raw / p;
  return (n <= 1 ? 1 : n <= 2 ? 2 : n <= 2.5 ? 2.5 : n <= 5 ? 5 : 10) * p;
}
