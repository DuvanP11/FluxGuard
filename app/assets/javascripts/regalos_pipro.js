// app/assets/javascripts/regalos_pipro.js
// ════════════════════════════════════════════════════════════════════════
// CONTROL DE REGALOS PIPRO — vista view-regalos_pipro (ítem propio del
// sidebar), en dashboard.html.erb.
//
// Api::RegalosPiproController/cargar trae una fila por piloto con la
// clasificación de la query del área (gana_pipro, se_le_cargo_pipro,
// clasificacion, motivo_no_gana) y lo que agrega RegalosPipro:
// estado_pago (BIEN PAGADO / MAL PAGADO / NO PAGADO / SIN DERECHO),
// categoria (bien|mal), valor_regalo y observacion.
//
// Rango, base (compra / activación PiPro), moneda, condiciones de la campaña
// e IDs se consultan en ClickHouse; ciudad, bien/mal, estado y texto filtran
// aquí y se mandan también al Excel y al email para que el informe salga igual
// a la pantalla. Las estadísticas se recalculan sobre lo filtrado (mismas
// reglas que RegalosPipro.estadisticas, que arma el Excel).
//
// Condiciones de la campaña (panel ⚙️): espejo de
// RegalosPipro::CONDICIONES_DEF. Se recuerdan por navegador (localStorage);
// el servidor las valida y devuelve las que aplicó.
//
// Gráficos: anillos y tortas en SVG propio (_rpDonut), paleta en
// dashboard.css (#view-regalos_pipro, validada claro/oscuro). Cada gráfico
// lleva leyenda con valor y %, y tooltip al pasar el mouse.
// ════════════════════════════════════════════════════════════════════════

let _rp = { filas: [], cat: '', bloq: false, tab: 'stats', cargado: false, buscando: false, cond: null, condTxt: '' };

// Estado de pago = estado (paleta de estados, nunca la categórica).
const _RP_ESTADO_COLOR = {
  'BIEN PAGADO': 'var(--rp-good)',    'SIN DERECHO': 'var(--rp-neutral)',
  'NO PAGADO':   'var(--rp-serious)', 'MAL PAGADO':  'var(--rp-critical)',
};
const _RP_ESTADO_ICONO = { 'BIEN PAGADO': '✅', 'SIN DERECHO': '➖', 'NO PAGADO': '⚠️', 'MAL PAGADO': '❌' };
const _RP_SERIES = ['var(--rp-s1)', 'var(--rp-s2)', 'var(--rp-s3)', 'var(--rp-s4)', 'var(--rp-s5)'];
const _rpH = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const _rpNum = n => Math.round(Number(n) || 0).toLocaleString('es-CO');
const _rpMoney = n => '$ ' + Math.round(Number(n) || 0).toLocaleString('es-CO');
// Compacto para leyendas y centros de gráfico ($427K, $1,2M); el tooltip lleva el valor completo.
const _rpMoneyCorto = n => { const v = Number(n) || 0, a = Math.abs(v);
  return a >= 1e9 ? `$${(v / 1e9).toFixed(1)}MM` : a >= 1e6 ? `$${(v / 1e6).toFixed(1)}M` : a >= 1e3 ? `$${Math.round(v / 1e3)}K` : `$${Math.round(v)}`; };
const _rpIso = d => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const _rpVal = id => (document.getElementById(id)?.value || '').trim();

// ── Condiciones de la campaña ───────────────────────────────────────────
const _RP_COND_DEF = {
  umbral: 30, margen_dias: 0, dias_min: 0, dias_max: 30, fecha_activacion: 'enrolamiento',
  req_activacion: true, sin_expulsion: true, sin_suspension: true, tolerancia_min: 10,
};
const _RP_COND_NUM  = ['umbral', 'margen_dias', 'dias_min', 'dias_max', 'tolerancia_min'];
const _RP_COND_BOOL = ['req_activacion', 'sin_expulsion', 'sin_suspension'];
// v2: regla del free trial (#215). La clave cambia para no arrastrar las
// condiciones guardadas con la regla vieja (regalo de 7 días contra la compra).
const _RP_COND_KEY  = 'rp_condiciones_v2';
const _RP_FECHA_ACT_TXT = { enrolamiento: 'primera activación como piloto', registro: 'creación de la cuenta', actual: 'fecha de activación actual', primera: '1ª activación', segunda: '2ª activación' };

function _rpCondGuardadas(){
  try {
    const c = JSON.parse(localStorage.getItem(_RP_COND_KEY) || 'null');
    return (c && typeof c === 'object') ? { ..._RP_COND_DEF, ...c } : { ..._RP_COND_DEF };
  } catch (_) { return { ..._RP_COND_DEF }; }
}

function _rpCondAlForm(c){
  _RP_COND_NUM.forEach(k => { const el = document.getElementById('rp-c-' + k); if (el) el.value = c[k]; });
  _RP_COND_BOOL.forEach(k => { const el = document.getElementById('rp-c-' + k); if (el) el.checked = !!c[k]; });
  const fa = document.getElementById('rp-c-fecha_activacion');
  if (fa) fa.value = c.fecha_activacion;
  _rpCondPintarResumen();
}

function _rpCondDelForm(){
  const c = { ..._RP_COND_DEF };
  _RP_COND_NUM.forEach(k => {
    const v = parseInt(document.getElementById('rp-c-' + k)?.value, 10);
    if (!isNaN(v)) c[k] = v;
  });
  _RP_COND_BOOL.forEach(k => { const el = document.getElementById('rp-c-' + k); if (el) c[k] = el.checked; });
  c.fecha_activacion = document.getElementById('rp-c-fecha_activacion')?.value || 'enrolamiento';
  return c;
}

const _rpCondEsDef = c => Object.keys(_RP_COND_DEF).every(k => c[k] === _RP_COND_DEF[k]);
const _rpUmbralTxt = c => c.margen_dias ? `${c.umbral} ± ${c.margen_dias} días` : `${c.umbral} días`;

function _rpCondTexto(c){
  const bloq = [c.sin_expulsion && 'sin expulsión', c.sin_suspension && 'sin suspensión'].filter(Boolean);
  return [
    `regalo de ${_rpUmbralTxt(c)}`,
    `regalo entre ${c.dias_min} y ${c.dias_max} días desde la ${_RP_FECHA_ACT_TXT[c.fecha_activacion] || ''}`,
    'sin servicios previos como piloto, cobro ni free trial previo',
    bloq.length === 2 ? 'sin expulsión ni suspensión' : (bloq[0] || 'acepta pilotos con bloqueos'),
    c.req_activacion ? '' : 'no exige fecha de activación',
    `cobro de PiPro a ±${c.tolerancia_min} min = falla`,
  ].filter(Boolean).join(' · ');
}

function _rpCondPintarResumen(){
  const el = document.getElementById('rp-cond-resumen');
  if (!el) return;
  const c = _rpCondDelForm();
  const def = _rpCondEsDef(c);
  el.innerHTML = `${def ? 'Condiciones de la campaña (por defecto)' : '<b>Condiciones ajustadas</b>'}: ${_rpH(_rpCondTexto(c))}`;
  el.style.color = def ? 'var(--text3)' : 'var(--rp-serious)';
}

function rpCondToggle(){
  const p = document.getElementById('rp-cond-panel');
  if (p) p.style.display = p.style.display === 'none' ? '' : 'none';
}

function rpCondRestablecer(){
  _rpCondAlForm({ ..._RP_COND_DEF });
}

function rpCondAplicar(){
  const c = _rpCondDelForm();
  if (c.umbral < 1 || c.umbral > 365) { alert('Los días del regalo deben estar entre 1 y 365.'); return; }
  if (c.margen_dias < 0 || c.margen_dias > 30) { alert('El margen de días debe estar entre 0 y 30.'); return; }
  if (c.dias_min > c.dias_max) { alert('Los días mínimos no pueden superar a los máximos.'); return; }
  if (c.tolerancia_min < 0 || c.tolerancia_min > 1440) { alert('La tolerancia debe estar entre 0 y 1440 minutos.'); return; }
  try { localStorage.setItem(_RP_COND_KEY, JSON.stringify(c)); } catch (_) {}
  _rpCondPintarResumen();
  document.getElementById('rp-cond-panel').style.display = 'none';
  rpBuscar();
}

// ── Apertura (switchView('regalos_pipro') llama a _rpInit) ──────────────
function _rpInit(){
  const d = document.getElementById('rp-desde');
  if (d && !d.value){
    // Por defecto el mes en curso.
    const hoy = new Date();
    d.value = _rpIso(new Date(hoy.getFullYear(), hoy.getMonth(), 1));
    document.getElementById('rp-hasta').value = _rpIso(hoy);
  }
  if (!_rp.condIniciadas){ _rpCondAlForm(_rpCondGuardadas()); _rp.condIniciadas = true; }
  _rpPintarBotones();
  if (!_rp.cargado) _rpContenido('<div style="text-align:center;padding:40px;color:var(--text3);font-size:13px">Elegí el rango y presioná "Buscar"</div>');
}

// Parámetros de la consulta. conLocales: suma ciudad/categoría/estado
// (Excel y email los usan para recortar el informe a lo que se ve).
function _rpParams(conLocales){
  const p = {
    desde: _rpVal('rp-desde'), hasta: _rpVal('rp-hasta'),
    base: _rpVal('rp-base') || 'regalo', moneda: _rpVal('rp-moneda'),
    ids: _rpVal('rp-ids').split(/[\s,;]+/).filter(Boolean).join(','),
  };
  const c = _rpCondDelForm();
  _RP_COND_NUM.forEach(k => { p[k] = String(c[k]); });
  _RP_COND_BOOL.forEach(k => { p[k] = c[k] ? '1' : '0'; });
  p.fecha_activacion = c.fecha_activacion;
  if (conLocales){
    p.ciudad = _rpVal('rp-ciudad');
    p.categoria = _rp.cat;
    p.estado = _rpVal('rp-estado');
  }
  return p;
}

const _rpQS = p => Object.entries(p).filter(([, v]) => v !== '' && v != null)
  .map(([k, v]) => `${k}=${encodeURIComponent(v)}`).join('&');

async function rpBuscar(){
  if (_rp.buscando) return;
  const p = _rpParams(false);
  if (!p.ids && (!p.desde || !p.hasta)) { alert('Elegí el rango de fechas o ingresá un ID.'); return; }
  if (!p.ids && p.desde > p.hasta) { alert('"Desde" no puede ser posterior a "Hasta".'); return; }

  _rp.buscando = true;
  const est = document.getElementById('rp-estado-carga');
  if (est) est.textContent = '⏳ Consultando ClickHouse…';
  _rpContenido('<div style="text-align:center;padding:40px;color:var(--text3);font-size:13px">⏳ Cargando pilotos con PiPro… (puede tardar un par de minutos)</div>');
  try {
    const r = await fetch(`${API}/api/regalos_pipro/cargar?${_rpQS(p)}`, { headers: { 'X-Token': _sesionToken } });
    const d = await r.json().catch(() => ({}));
    if (!r.ok || !d.ok) throw new Error(d.error || `HTTP ${r.status}`);
    _rp.filas = d.filas || [];
    _rp.cond = d.condiciones || _rpCondDelForm();
    _rp.condTxt = d.resumen_condiciones || _rpCondTexto(_rp.cond);
    _rp.cargado = true;
    _rpLlenarCiudades();
    if (est) est.textContent = `${_rpNum(_rp.filas.length)} pilotos`;
    rpRender();
  } catch (e) {
    if (est) est.textContent = '';
    _rpContenido(`<div style="text-align:center;padding:40px;color:#dc2626;font-size:13px">❌ ${_rpH(e.message)}</div>`);
  } finally {
    _rp.buscando = false;
  }
}

// Ciudad: la fuente trae la misma ciudad escrita de varias formas (Bogota,
// Bogotá, Bogotá D.C, Bogotá, D.C.…). La clave ignora tildes, mayúsculas y
// puntuación, y Bogotá en cualquier variante es "Bogotá D.C.". Espejo de
// RegalosPipro.clave_ciudad (el Excel y el email filtran igual).
function _rpCiudadClave(c){
  const k = String(c || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]/g, '');
  return /^(santafede)?bogota/.test(k) ? 'bogota' : k;
}

const _rpCiudadEtiqueta = c => (_rp.ciudades || {})[_rpCiudadClave(c)] || c;

function _rpLlenarCiudades(){
  const sel = document.getElementById('rp-ciudad');
  if (!sel) return;
  const actual = sel.value;
  // Por clave, la variante con tildes y, a igualdad, la más frecuente.
  const cuenta = {};
  _rp.filas.forEach(f => { if (f.ciudad) cuenta[f.ciudad] = (cuenta[f.ciudad] || 0) + 1; });
  const tildes = c => (c.normalize('NFD').match(/[\u0300-\u036f]/g) || []).length;
  _rp.ciudades = {};
  Object.keys(cuenta).sort((a, b) => tildes(b) - tildes(a) || cuenta[b] - cuenta[a]).forEach(c => {
    const k = _rpCiudadClave(c);
    if (k && !_rp.ciudades[k]) _rp.ciudades[k] = k === 'bogota' ? 'Bogotá D.C.' : c;
  });
  const ciudades = Object.values(_rp.ciudades).sort((a, b) => a.localeCompare(b));
  sel.innerHTML = '<option value="">Todas</option>' + ciudades.map(c => `<option value="${_rpH(c)}">${_rpH(c)}</option>`).join('');
  if (ciudades.includes(actual)) sel.value = actual;
}

// Enlaces del menú lateral (flyout): abren el módulo en una pestaña.
function rpIrA(tab){
  switchView('regalos_pipro');
  rpSetTab(tab);
}

// ── Filtros locales ─────────────────────────────────────────────────────
// Limpiar: quita el ID buscado y los filtros locales (pago, estado, ciudad,
// texto) y vuelve a consultar el rango de fechas. Las condiciones de la
// campaña no se tocan: se restablecen desde su propio panel.
function rpLimpiar(){
  ['rp-ids', 'rp-texto', 'rp-ciudad', 'rp-estado'].forEach(id => { const el = document.getElementById(id); if (el) el.value = ''; });
  _rp.cat = '';
  _rp.bloq = false;
  _rpPintarBotones();
  rpBuscar();
}

function rpSetCategoria(cat){
  _rp.cat = cat;
  _rpPintarBotones();
  rpRender();
}

// Con bloqueo al regalo: suspensión o expulsión vigente cuando se cargó el
// regalo (el backend ya lo decide por status_cd). Se combina con los demás
// filtros; activarlo lleva al Detallado.
function _rpBloqueado(f){
  return Number(f.expulsiones_vigentes) > 0 || Number(f.suspensiones_vigentes) > 0;
}

function rpSetBloqueo(on = !_rp.bloq){
  _rp.bloq = on;
  if (on) _rp.tab = 'detalle';
  _rpPintarBotones();
  rpRender();
}

function rpSetTab(tab){
  _rp.tab = tab;
  _rpPintarBotones();
  rpRender();
}

function _rpPintarBotones(){
  const pintar = (sel, attr, activo, color) => document.querySelectorAll(sel).forEach(b => {
    const on = b.getAttribute(attr) === activo;
    b.style.background = on ? color : 'var(--surface2)';
    b.style.color = on ? '#fff' : 'var(--text2)';
  });
  pintar('#rp-cat-btns button', 'data-cat', _rp.cat, _rp.cat === 'mal' ? '#dc2626' : _rp.cat === 'bien' ? '#16a34a' : '#6d28d9');
  pintar('#rp-tabs button', 'data-tab', _rp.tab, '#6d28d9');
  pintar('#rp-bloq-btn', 'data-bloq', String(_rp.bloq), 'var(--rp-otros, #64748b)');
}

function _rpFiltradas(){
  const ciudad = _rpVal('rp-ciudad');
  const estado = _rpVal('rp-estado');
  const txt = _rpVal('rp-texto').toLowerCase();
  return _rp.filas.filter(f =>
    (!ciudad || _rpCiudadClave(f.ciudad) === _rpCiudadClave(ciudad)) &&
    (!_rp.cat || f.categoria === _rp.cat) &&
    (!_rp.bloq || _rpBloqueado(f)) &&
    (!estado || f.estado_pago === estado) &&
    (!txt || String(f.id_driver).toLowerCase().includes(txt) || String(f.nombre || '').toLowerCase().includes(txt)));
}

// ── Estadísticas (espejo de RegalosPipro.estadisticas) ──────────────────
function _rpNormMotivo(m){
  if (/^no era nuevo/.test(m)) return `no era nuevo (más de ${(_rp.cond || _RP_COND_DEF).dias_max} días desde activación)`;
  if (/^el regalo fue de/.test(m)) return 'regalo de duración distinta al umbral';
  return m.trim();
}

function _rpStats(filas){
  const cuenta = (arr, fn) => arr.reduce((n, f) => n + (fn(f) ? 1 : 0), 0);
  const suma = (arr, fn) => arr.reduce((n, f) => n + (Number(fn(f)) || 0), 0);
  const regalados = filas.filter(f => f.se_le_cargo_pipro === 'REGALADO');
  const ganaron = filas.filter(f => f.gana_pipro === 'SI GANABA');

  const meses = {};
  regalados.forEach(f => {
    const m = (f.fecha_primer_pipro || '').slice(0, 7) || 'Sin fecha';
    const r = meses[m] ||= { mes: m, regalos: 0, valor: 0, validos: 0, perdida: 0, valor_perdida: 0 };
    r.regalos++; r.valor += Number(f.valor_regalo) || 0;
    if (f.estado_pago === 'BIEN PAGADO') r.validos++;
    if (f.estado_pago === 'MAL PAGADO') { r.perdida++; r.valor_perdida += Number(f.valor_regalo) || 0; }
  });

  const motivos = {};
  filas.filter(f => f.gana_pipro !== 'SI GANABA').forEach(f =>
    String(f.motivo_no_gana || '').split(' | ').map(_rpNormMotivo).filter(Boolean)
      .forEach(m => { motivos[m] = (motivos[m] || 0) + 1; }));

  const ciudades = {};
  filas.forEach(f => {
    const c = f.ciudad || 'Sin ciudad';
    const r = ciudades[c] ||= { ciudad: c, pilotos: 0, ganaron: 0, no_ganaron: 0, regalos: 0, bien: 0, mal: 0, mal_pagados: 0, no_pagados: 0, valor_regalos: 0 };
    r.pilotos++;
    f.gana_pipro === 'SI GANABA' ? r.ganaron++ : r.no_ganaron++;
    if (f.se_le_cargo_pipro === 'REGALADO') { r.regalos++; r.valor_regalos += Number(f.valor_regalo) || 0; }
    f.categoria === 'mal' ? r.mal++ : r.bien++;
    if (f.estado_pago === 'MAL PAGADO') r.mal_pagados++;
    if (f.estado_pago === 'NO PAGADO') r.no_pagados++;
  });

  return {
    kpis: {
      pilotos: filas.length, ganaron: ganaron.length, no_ganaron: filas.length - ganaron.length,
      regalos: regalados.length, valor_regalos: suma(regalados, f => f.valor_regalo),
      bien: cuenta(filas, f => f.categoria === 'bien'), mal: cuenta(filas, f => f.categoria === 'mal'),
      bien_pagados: cuenta(filas, f => f.estado_pago === 'BIEN PAGADO'),
      mal_pagados: cuenta(filas, f => f.estado_pago === 'MAL PAGADO'),
      no_pagados: cuenta(filas, f => f.estado_pago === 'NO PAGADO'),
      sin_derecho: cuenta(filas, f => f.estado_pago === 'SIN DERECHO'),
      valor_perdida: suma(filas.filter(f => f.estado_pago === 'MAL PAGADO'), f => f.valor_regalo),
    },
    regalos_mes: Object.values(meses).sort((a, b) => b.mes.localeCompare(a.mes)),
    motivos: Object.entries(motivos).map(([motivo, pilotos]) => ({ motivo, pilotos })).sort((a, b) => b.pilotos - a.pilotos),
    ciudades: Object.values(ciudades).sort((a, b) => b.pilotos - a.pilotos),
  };
}

// ── Render ──────────────────────────────────────────────────────────────
function _rpContenido(html){
  const el = document.getElementById('rp-contenido');
  if (el) el.innerHTML = html;
}

const _RP_TH = 'padding:9px 10px;text-align:left;font-size:11px;font-weight:700;color:var(--text2);white-space:nowrap';
const _RP_TD = 'padding:8px 10px;font-size:12px;border-top:1px solid var(--border);vertical-align:top';
const _rpCaja = (titulo, cuerpo, extra = '') =>
  `<div style="background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);overflow:hidden;${extra}">
     <div style="padding:12px 14px;border-bottom:1px solid var(--border);font-size:13px;font-weight:700">${titulo}</div>
     <div style="overflow-x:auto">${cuerpo}</div></div>`;
const _rpTabla = (cols, filasHtml, vacio = 'Sin datos') =>
  `<table style="width:100%;border-collapse:collapse">
     <thead><tr style="background:var(--surface2)">${cols.map(c => `<th style="${_RP_TH}">${c}</th>`).join('')}</tr></thead>
     <tbody>${filasHtml || `<tr><td colspan="${cols.length}" style="${_RP_TD};text-align:center;color:var(--text3);padding:24px">${vacio}</td></tr>`}</tbody>
   </table>`;
const _rpBadge = estado =>
  `<span style="display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:10px;font-size:11px;font-weight:700;color:var(--text1);border:1px solid var(--border);white-space:nowrap">` +
  `<span style="width:9px;height:9px;border-radius:50%;background:${_RP_ESTADO_COLOR[estado] || 'var(--rp-neutral)'}"></span>${_RP_ESTADO_ICONO[estado] || ''} ${_rpH(estado)}</span>`;

// ── Gráficos de anillo / torta ──────────────────────────────────────────
// segs: [{ label, value, color }]. pie=true dibuja torta (sin hueco).
// Las tajadas van separadas por un trazo de 2px del color de la superficie;
// la leyenda siempre muestra valor y % (los colores claros no alcanzan 3:1
// contra el fondo, así que el número va escrito, nunca solo el color).
function _rpArco(cx, cy, r0, r1, a0, a1){
  if (a1 - a0 >= 2 * Math.PI - 1e-6) a1 = a0 + 2 * Math.PI - 1e-4;
  const pt = (r, a) => `${(cx + r * Math.sin(a)).toFixed(2)} ${(cy - r * Math.cos(a)).toFixed(2)}`;
  const largo = a1 - a0 > Math.PI ? 1 : 0;
  if (r0 <= 0) return `M ${cx} ${cy} L ${pt(r1, a0)} A ${r1} ${r1} 0 ${largo} 1 ${pt(r1, a1)} Z`;
  return `M ${pt(r1, a0)} A ${r1} ${r1} 0 ${largo} 1 ${pt(r1, a1)} L ${pt(r0, a1)} A ${r0} ${r0} 0 ${largo} 0 ${pt(r0, a0)} Z`;
}

// Más de `max` categorías: las primeras max-1 y el resto agrupado en "Otros".
// max ≤ 5: la paleta categórica no se repite nunca (nada de colores cíclicos).
function _rpTop(items, max){
  if (items.length <= max) return items;
  const resto = items.slice(max - 1);
  return [...items.slice(0, max - 1), { label: `Otros (${resto.length})`, value: resto.reduce((a, s) => a + s.value, 0), color: 'var(--rp-otros)', otros: true }];
}

function _rpDonut({ titulo, nota = '', segs, centro = '', centroSub = '', pie = false, fmt = _rpNum, fmtCorto = fmt, pie_de = '' }){
  const total = segs.reduce((a, x) => a + (Number(x.value) || 0), 0);
  const C = 90, R = 80, r = pie ? 0 : 52;
  let svg;
  if (!total){
    svg = `<circle cx="${C}" cy="${C}" r="${(R + r) / 2}" fill="none" stroke="var(--surface2)" stroke-width="${R - r || R}"/>` +
          `<text x="${C}" y="${C + 4}" text-anchor="middle" font-size="12" fill="var(--text3)">Sin datos</text>`;
  } else {
    let a = 0;
    svg = segs.filter(x => x.value > 0).map(x => {
      const ang = x.value / total * 2 * Math.PI;
      const d = _rpArco(C, C, r, R, a, a + ang);
      a += ang;
      const tip = `${x.label}: ${fmt(x.value)} (${(x.value * 100 / total).toFixed(1)}%)`;
      return `<path d="${d}" fill="${x.color}" stroke="var(--surface)" stroke-width="2" data-rp-tip="${_rpH(tip)}" style="cursor:default"/>`;
    }).join('');
    if (!pie && centro !== ''){
      svg += `<text x="${C}" y="${C + (centroSub ? 2 : 7)}" text-anchor="middle" font-size="${String(centro).length > 9 ? 15 : 21}" font-weight="700" fill="var(--text1)">${_rpH(centro)}</text>`;
      if (centroSub) svg += `<text x="${C}" y="${C + 20}" text-anchor="middle" font-size="11" fill="var(--text2)">${_rpH(centroSub)}</text>`;
    }
  }
  const leyenda = segs.map(x => {
    const pct = total ? (x.value * 100 / total).toFixed(1) : '0.0';
    return `<div class="rp-leg-item" data-rp-tip="${_rpH(`${x.label}: ${fmt(x.value)} (${pct}%)`)}">
        <span class="rp-leg-sw" style="background:${x.color}"></span>
        <span class="rp-leg-lbl">${_rpH(x.label)}</span>
        <span class="rp-leg-val">${fmtCorto(x.value)}</span><span class="rp-leg-pct">${pct}%</span></div>`;
  }).join('');
  return `<div class="rp-chart">
      <div class="rp-chart-tit">${titulo}${nota ? `<span>${nota}</span>` : ''}</div>
      <div class="rp-chart-body">
        <svg viewBox="0 0 180 180" width="180" height="180" role="img" aria-label="${_rpH(titulo.replace(/<[^>]+>/g, ''))}">${svg}</svg>
        <div class="rp-leg">${leyenda}</div>
      </div>
      ${pie_de ? `<div class="rp-chart-pie">${pie_de}</div>` : ''}
    </div>`;
}

// Tooltip compartido por todos los gráficos (delegación sobre la vista).
function _rpTooltip(){
  let tip = document.getElementById('rp-tip');
  if (tip) return;
  tip = document.createElement('div');
  tip.id = 'rp-tip';
  tip.className = 'rp-tip';
  document.body.appendChild(tip);
  const vista = document.getElementById('view-regalos_pipro');
  if (!vista) return;
  vista.addEventListener('mousemove', e => {
    const t = e.target.closest('[data-rp-tip]');
    if (!t) { tip.style.display = 'none'; return; }
    tip.textContent = t.getAttribute('data-rp-tip');
    tip.style.display = 'block';
    const x = Math.min(e.clientX + 14, window.innerWidth - tip.offsetWidth - 8);
    tip.style.left = `${x}px`;
    tip.style.top = `${e.clientY + 14}px`;
  });
  vista.addEventListener('mouseleave', () => { tip.style.display = 'none'; });
}

const _rpSegsEstado = k => [
  { label: 'Bien pagado',            value: k.bien_pagados, color: _RP_ESTADO_COLOR['BIEN PAGADO'] },
  { label: 'Sin derecho (correcto)', value: k.sin_derecho,  color: _RP_ESTADO_COLOR['SIN DERECHO'] },
  { label: 'No pagado (bono faltante)', value: k.no_pagados, color: _RP_ESTADO_COLOR['NO PAGADO'] },
  { label: 'Mal pagado (regalo sin derecho)', value: k.mal_pagados, color: _RP_ESTADO_COLOR['MAL PAGADO'] },
];

function rpRender(){
  if (!_rp.cargado) return;
  _rpTooltip();
  const filas = _rpFiltradas();
  const st = _rpStats(filas);
  _rpPanelInsight(filas, st);
  const vistas = { stats: _rpVistaStats, pagos: _rpVistaPagos, ciudades: _rpVistaCiudades, obs: _rpVistaObs, detalle: _rpVistaDetalle };
  _rpContenido((vistas[_rp.tab] || _rpVistaStats)(filas, st));
}

// ── Insights: conclusiones automáticas sobre lo filtrado ────────────────
// Cada insight: { nivel: 'bien'|'alerta'|'critico'|'info', texto (HTML) }.
// Solo se emite lo que tiene datos detrás; los números van en negrita.
const _RP_INS_NIVEL = {
  critico: { icono: '❌', color: 'var(--rp-critical)', nombre: 'Crítico' },
  alerta:  { icono: '⚠️', color: 'var(--rp-serious)',  nombre: 'Atención' },
  bien:    { icono: '✅', color: 'var(--rp-good)',     nombre: 'Bien' },
  info:    { icono: '💡', color: 'var(--rp-s1)',       nombre: 'Dato' },
};

function _rpInsights(filas, st){
  const k = st.kpis;
  const out = [];
  const b = v => `<b>${v}</b>`;
  const pct = (a, t) => t ? Math.round(a * 100 / t) : 0;
  if (!k.pilotos) return out;

  // 1. Precisión del gasto: de lo regalado, cuánto fue sin derecho.
  if (k.regalos){
    const pPerdida = pct(k.mal_pagados, k.regalos);
    const malos = filas.filter(f => f.estado_pago === 'MAL PAGADO');
    const causas = {};
    malos.forEach(f => new Set(String(f.motivo_no_gana || '').split(' | ').map(_rpNormMotivo).filter(Boolean))
      .forEach(m => { causas[m] = (causas[m] || 0) + 1; }));
    const causa = Object.entries(causas).sort((a, c) => c[1] - a[1])[0];
    out.push({
      nivel: pPerdida >= 20 ? 'critico' : pPerdida > 0 ? 'alerta' : 'bien',
      texto: pPerdida
        ? `${b(pPerdida + '%')} de los regalos (${b(_rpNum(k.mal_pagados))} de ${_rpNum(k.regalos)}) se dieron sin derecho: ${b(_rpMoney(k.valor_perdida))} de pérdida.` +
          (causa ? ` La causa más frecuente: ${b(_rpH(causa[0]))} (${_rpNum(causa[1])} casos).` : '')
        : `Los ${b(_rpNum(k.regalos))} regalos entregados se dieron a pilotos que cumplían las condiciones.`,
    });
  }

  // 2. Bono faltante: cumplían y no recibieron regalo.
  if (k.no_pagados){
    const elegibles = k.bien_pagados + k.no_pagados;
    out.push({
      nivel: 'alerta',
      texto: `${b(_rpNum(k.no_pagados))} pilotos cumplían las condiciones y ${b('no recibieron el regalo')} ` +
             `(${pct(k.no_pagados, elegibles)}% de los que tenían derecho). Revisalos en Bien / Mal pagados → estado "No pagado".`,
    });
  } else if (k.bien_pagados){
    out.push({ nivel: 'bien', texto: `Todos los pilotos con derecho (${b(_rpNum(k.bien_pagados))}) recibieron su regalo.` });
  }

  // 3. Cobertura: cuántos de los evaluados ganaban.
  out.push({
    nivel: 'info',
    texto: `${b(pct(k.ganaron, k.pilotos) + '%')} de los pilotos evaluados ganaba el regalo (${_rpNum(k.ganaron)} de ${_rpNum(k.pilotos)}).` +
           (st.motivos[0] ? ` El motivo principal para no ganar: ${b(_rpH(st.motivos[0].motivo))} (${pct(st.motivos[0].pilotos, k.no_ganaron)}% de los que no ganaron).` : ''),
  });

  // 4. Ciudades: la de más mal pagados y la de peor tasa (con volumen mínimo).
  const conMal = st.ciudades.filter(c => c.mal > 0);
  if (conMal.length){
    const masMal = [...conMal].sort((a, c) => c.mal - a.mal)[0];
    const minimo = Math.max(5, Math.round(k.pilotos * 0.03));
    const tasa = conMal.filter(c => c.pilotos >= minimo).sort((a, c) => c.mal / c.pilotos - a.mal / a.pilotos)[0];
    let t = `${b(_rpH(masMal.ciudad))} concentra la mayor cantidad de mal pagados: ${b(_rpNum(masMal.mal))} (${pct(masMal.mal, k.mal)}% del total).`;
    if (tasa && tasa.ciudad !== masMal.ciudad)
      t += ` La peor proporción la tiene ${b(_rpH(tasa.ciudad))}: ${b(pct(tasa.mal, tasa.pilotos) + '%')} de sus pilotos.`;
    out.push({ nivel: pct(masMal.mal, masMal.pilotos) >= 30 ? 'alerta' : 'info', texto: t });
  }

  // 5. Tendencia: último mes con regalos contra el anterior.
  const meses = [...st.regalos_mes].filter(m => m.mes !== 'Sin fecha').sort((a, c) => a.mes.localeCompare(c.mes));
  if (meses.length >= 2){
    const [ant, ult] = meses.slice(-2);
    const delta = ant.regalos ? Math.round((ult.regalos - ant.regalos) * 100 / ant.regalos) : 0;
    const pUlt = pct(ult.perdida, ult.regalos), pAnt = pct(ant.perdida, ant.regalos);
    out.push({
      nivel: pUlt > pAnt ? 'alerta' : 'info',
      texto: `En ${b(ult.mes)}${ult.mes === _rpIso(new Date()).slice(0, 7) ? ' (mes en curso)' : ''} se dieron ${b(_rpNum(ult.regalos))} regalos (${delta >= 0 ? '+' : ''}${delta}% vs ${ant.mes}); ` +
             `los regalos sin derecho ${pUlt > pAnt ? 'subieron' : pUlt < pAnt ? 'bajaron' : 'se mantuvieron'} de ${pAnt}% a ${b(pUlt + '%')}.`,
    });
  }

  // 6. Bloqueos al comprar y cuántos igual recibieron regalo.
  const bloq = filas.filter(f => Number(f.expulsiones_vigentes) > 0 || Number(f.suspensiones_vigentes) > 0);
  if (bloq.length){
    const conRegalo = bloq.filter(f => f.se_le_cargo_pipro === 'REGALADO').length;
    out.push({
      nivel: conRegalo ? 'critico' : 'info',
      texto: `${b(_rpNum(bloq.length))} pilotos estaban suspendidos o expulsados al recibir el regalo` +
             (conRegalo ? ` y ${b(_rpNum(conRegalo))} de ellos igual recibieron el regalo.` : '; ninguno recibió regalo.'),
    });
  }

  // 7. Reactivados (2ª activación) y pilotos sin beneficio registrado.
  const react = filas.filter(f => f.segunda_activacion_piloto).length;
  if (react) out.push({ nivel: 'info', texto: `${b(_rpNum(react))} pilotos (${pct(react, k.pilotos)}%) son reactivados: tienen una 2ª activación como piloto. Si la campaña es solo para nuevos, revisá la condición "Activación del piloto que cuenta".` });
  const sinBen = filas.filter(f => f.se_le_cargo_pipro === 'SIN BENEFICIO').length;
  if (sinBen) out.push({ nivel: 'alerta', texto: `${b(_rpNum(sinBen))} pilotos sin registro en driver_pro_benefits: no se puede saber si recibieron el regalo.` });
  const cobrados = filas.filter(f => Number(f.n_compras_pipro) > 0).length;
  if (cobrados) out.push({ nivel: 'critico', texto: `A ${b(_rpNum(cobrados))} pilotos se les cobró PiPro al activar el regalo: el regalo es gratis y vale el plan semanal, cualquier cobro es falla.` });

  // 8. Condiciones distintas a las de la query.
  if (_rp.cond && !_rpCondEsDef({ ..._RP_COND_DEF, ..._rp.cond })){
    out.push({ nivel: 'info', texto: `Resultados con ${b('condiciones ajustadas')}: ${_rpH(_rp.condTxt)}. Restablecelas para volver a las de la campaña.` });
  }
  return out;
}

// Acciones sugeridas según lo encontrado (reglas fijas, sin texto libre).
function _rpRecomendaciones(filas, st){
  const k = st.kpis;
  const c = _rp.cond || _RP_COND_DEF;
  const out = [];
  const b = v => `<b>${v}</b>`;
  const malos = filas.filter(f => f.estado_pago === 'MAL PAGADO');
  const causas = {};
  // Cada causa cuenta una vez por piloto: un piloto expulsado y suspendido, o
  // "no era nuevo" y "ya era piloto", es un solo regalo mal dado.
  malos.forEach(f => new Set(String(f.motivo_no_gana || '').split(' | ').filter(Boolean).map(m => {
    return /se le cobro/.test(m) ? 'cobro' : /free trial antes/.test(m) ? 'repetido' : /expulsado|suspendido/.test(m) ? 'bloqueo' : /sin fecha de activacion/.test(m) ? 'activacion'
      : /no era nuevo|despues del regalo|ya era piloto/.test(m) ? 'ventana' : /regalo fue de/.test(m) ? 'duracion' : /driver_pro_benefits/.test(m) ? 'registro' : 'otro';
  })).forEach(clave => { causas[clave] = (causas[clave] || 0) + 1; }));
  const ACCION = {
    cobro:      n => `Revisar los cobros de PiPro hechos al activar el regalo (${b(n)} pilotos pagaron un PiPro que debía ser gratis).`,
    repetido:   n => `No repetir el PiPro gratis: ${b(n)} pilotos ya habían recibido uno antes.`,
    bloqueo:    n => `Bloquear el regalo a pilotos con suspensión o expulsión vigente (${b(n)} regalos se dieron así).`,
    activacion: n => `Exigir la fecha de activación del piloto antes de cargar el regalo (${b(n)} regalos sin ella).`,
    ventana:    n => `Dar el PiPro gratis solo a pilotos nuevos (activados entre ${c.dias_min} y ${c.dias_max} días antes del regalo): ${b(n)} regalos fueron a pilotos antiguos.`,
    duracion:   n => `Configurar el regalo con ${b(_rpUmbralTxt(c))} de duración (${b(n)} regalos con otra duración).`,
    registro:   n => `Revisar ${b(n)} regalos sin registro completo en driver_pro_benefits.`,
  };
  Object.entries(causas).sort((a, x) => x[1] - a[1]).forEach(([clave, n]) => { if (ACCION[clave]) out.push(ACCION[clave](n)); });
  if (k.mal_pagados) out.push(`Evaluar la recuperación o el ajuste de ${b(_rpMoney(k.valor_perdida))} regalados sin derecho (${b(_rpNum(k.mal_pagados))} pilotos).`);
  if (k.no_pagados) out.push(`Cargar el regalo pendiente a ${b(_rpNum(k.no_pagados))} pilotos con derecho: <a href="#" onclick="document.getElementById('rp-estado').value='NO PAGADO';rpSetTab('pagos');return false">ver la lista</a> y exportar el informe gerencial.`);
  const peor = st.ciudades.filter(x => x.pilotos >= Math.max(5, Math.round(k.pilotos * 0.03)) && x.mal)
    .sort((a, x) => x.mal / x.pilotos - a.mal / a.pilotos)[0];
  if (peor && peor.mal / peor.pilotos >= 0.3) out.push(`Revisar el proceso de carga en ${b(_rpH(peor.ciudad))}: ${Math.round(peor.mal * 100 / peor.pilotos)}% de sus pilotos quedaron mal pagados.`);
  if (!out.length) out.push('Sin acciones pendientes: los regalos del período se entregaron según las condiciones.');
  return out;
}

// Panel "Insight del período": resumen ejecutivo, indicadores con contexto,
// hallazgos, recomendaciones y casos prioritarios. Va arriba de las pestañas
// (en #rp-kpis) y se recalcula con cada filtro.
function _rpPanelInsight(filas, st){
  const el = document.getElementById('rp-kpis');
  if (!el) return;
  el.style.display = 'block';
  const k = st.kpis;
  const b = v => `<b>${v}</b>`;
  const pct = (a, t) => t ? Math.round(a * 100 / t) : 0;
  if (!k.pilotos){
    el.innerHTML = `<div class="rp-insight"><div class="rp-chart-tit">💡 Insight del período</div><div class="rp-ins-res">No hay pilotos con los filtros actuales.</div></div>`;
    return;
  }
  const ids = _rpVal('rp-ids');
  const BASE_TXT = { regalo: 'fecha del regalo', compra: 'primera compra', activacion: 'activación PiPro' };
  const periodo = ids ? 'la búsqueda por ID' : `${_rpVal('rp-desde')} → ${_rpVal('rp-hasta')} (por ${BASE_TXT[_rpVal('rp-base')] || 'fecha del regalo'})`;
  const nCiud = st.ciudades.filter(c => c.ciudad !== 'Sin ciudad').length;
  const promedio = k.regalos ? k.valor_regalos / k.regalos : 0;
  const pendiente = k.no_pagados * promedio;
  const pPerd = pct(k.mal_pagados, k.regalos);
  const pMal = pct(k.mal, k.pilotos);
  const veredicto = pPerd >= 20 || pMal >= 30 ? 'critico' : (k.mal ? 'alerta' : 'bien');
  const V = { critico: ['❌', 'Crítico', 'var(--rp-critical)'], alerta: ['⚠️', 'Requiere atención', 'var(--rp-serious)'], bien: ['✅', 'En orden', 'var(--rp-good)'] }[veredicto];

  const resumen = `En ${b(periodo)} se evaluaron ${b(_rpNum(k.pilotos))} pilotos que recibieron PiPro de regalo` +
    `${nCiud ? ` en ${b(_rpNum(nCiud))} ciudades` : ''}. ${b(_rpNum(k.ganaron))} (${pct(k.ganaron, k.pilotos)}%) se lo ganaban. ` +
    (k.regalos
      ? `Se entregaron ${b(_rpNum(k.regalos))} regalos por ${b(_rpMoney(k.valor_regalos))}: ${b(_rpNum(k.bien_pagados))} correctos (${pct(k.bien_pagados, k.regalos)}%) y ${b(_rpNum(k.mal_pagados))} sin derecho, con ${b(_rpMoney(k.valor_perdida))} de pérdida. `
      : 'No se entregaron regalos. ') +
    (k.no_pagados ? `Además, ${b(_rpNum(k.no_pagados))} pilotos con derecho no recibieron el regalo${promedio ? ` (≈ ${b(_rpMoney(pendiente))} pendientes)` : ''}. ` : '') +
    `En total, ${b(_rpNum(k.mal))} pilotos (${pMal}%) quedaron mal pagados.`;

  const ind = (valor, etiqueta, ctx, color, onclick = '') =>
    `<div class="rp-ind" style="border-left-color:${color}${onclick ? ';cursor:pointer' : ''}"${onclick ? ` onclick="${onclick}"` : ''}>
       <div class="rp-ind-v">${valor}</div><div class="rp-ind-l">${etiqueta}</div><div class="rp-ind-c">${ctx}</div></div>`;
  const conCobro = filas.filter(f => Number(f.n_compras_pipro) > 0).length;
  const bloqueados = filas.filter(_rpBloqueado).length;
  const indicadores = [
    ind(_rpNum(k.pilotos), 'Pilotos evaluados', `${_rpNum(nCiud)} ciudades`, 'var(--rp-s1)'),
    ind(`${pct(k.ganaron, k.pilotos)}%`, 'Ganaban el regalo', `${_rpNum(k.ganaron)} de ${_rpNum(k.pilotos)}`, 'var(--rp-s1)'),
    ind(_rpNum(k.regalos), 'Regalos entregados', _rpMoney(k.valor_regalos), 'var(--rp-s3)'),
    ind(k.regalos ? `${pct(k.bien_pagados, k.regalos)}%` : '—', 'Precisión del regalo', 'regalos que eran correctos', 'var(--rp-good)'),
    ind(_rpNum(k.bien), '✅ Bien pagados', `${pct(k.bien, k.pilotos)}% · clic para filtrar`, 'var(--rp-good)', "rpSetCategoria('bien')"),
    ind(_rpNum(k.mal), '❌ Mal pagados', `${pMal}% · clic para filtrar`, 'var(--rp-critical)', "rpSetCategoria('mal')"),
    ind(_rpNum(k.mal_pagados), 'Regalos sin derecho', `${_rpMoney(k.valor_perdida)} de pérdida`, 'var(--rp-critical)'),
    ind(_rpNum(conCobro), 'Regalos con cobro', 'se les cobró PiPro al activarlo', 'var(--rp-serious)'),
    ind(_rpMoney(promedio), 'Valor promedio regalo', 'por PiPro regalado', 'var(--rp-s3)'),
    ind(_rpNum(bloqueados), 'Con bloqueo al regalo', `suspendidos o expulsados · ${_rp.bloq ? 'clic para quitar el filtro' : 'clic para filtrar'}`, 'var(--rp-otros)', 'rpSetBloqueo()'),
  ].join('');

  const hallazgos = _rpInsights(filas, st).map(i => {
    const n = _RP_INS_NIVEL[i.nivel];
    return `<div class="rp-ins" style="border-left-color:${n.color}"><span class="rp-ins-ic" title="${n.nombre}">${n.icono}</span><span>${i.texto}</span></div>`;
  }).join('');
  const recs = _rpRecomendaciones(filas, st).map((r, i) => `<li><span class="rp-rec-n">${i + 1}</span><span>${r}</span></li>`).join('');

  const casos = [...filas.filter(f => f.categoria === 'mal')]
    .sort((a, x) => (Number(x.valor_regalo) || 0) - (Number(a.valor_regalo) || 0)).slice(0, 5)
    .map(f => `<tr><td>${_rpBadge(f.estado_pago)}</td><td><span style="font-family:monospace;font-size:11px">${_rpH(f.id_driver)}</span></td>
      <td>${_rpH(f.nombre)}</td><td>${_rpH(f.ciudad)}</td><td style="text-align:right;white-space:nowrap">${f.se_le_cargo_pipro === 'REGALADO' ? _rpMoney(f.valor_regalo) : '—'}</td>
      <td style="white-space:normal;min-width:260px">${_rpH(f.observacion)}</td></tr>`).join('');

  el.innerHTML = `<div class="rp-insight">
      <div class="rp-insight-head">
        <div class="rp-chart-tit">💡 Insight del período<span>${_rpH(periodo)} · ${_rpH(_rp.condTxt || _rpCondTexto(_rp.cond || _RP_COND_DEF))}</span></div>
        <span class="rp-veredicto" style="border-color:${V[2]}">${V[0]} ${V[1]}</span>
      </div>
      <div class="rp-ins-res">${resumen}</div>
      <div class="rp-ind-grid">${indicadores}</div>
      <div class="rp-insight-cols">
        <div><div class="rp-sec">🔎 Hallazgos</div>${hallazgos}</div>
        <div><div class="rp-sec">🛠️ Recomendaciones</div><ol class="rp-recs">${recs}</ol></div>
      </div>
      ${casos ? `<div class="rp-sec">🚩 Casos prioritarios <span>mal pagados de mayor valor · <a href="#" onclick="rpSetCategoria('mal');rpSetTab('obs');return false">ver todos</a></span></div>
        <div style="overflow-x:auto"><table class="rp-casos"><thead><tr><th>Estado</th><th>ID Piloto</th><th>Nombre</th><th>Ciudad</th><th>Valor regalo</th><th>Observación</th></tr></thead><tbody>${casos}</tbody></table></div>` : ''}
    </div>`;
}

function _rpVistaStats(filas, st){
  const k = st.kpis;
  const pct = (a, b) => b ? Math.round(a * 100 / b) : 0;
  const condTxt = _rp.condTxt || _rpCondTexto(_rp.cond || _RP_COND_DEF);

  const meses = [...st.regalos_mes].sort((a, b) => a.mes.localeCompare(b.mes));
  const segMeses = _rpTop(meses.map((m, i) => ({ label: m.mes, value: m.regalos, color: _RP_SERIES[i % _RP_SERIES.length] })), 5);
  const valorBien = filas.filter(f => f.estado_pago === 'BIEN PAGADO').reduce((a, f) => a + (Number(f.valor_regalo) || 0), 0);
  // Regalos según el tipo / trigger con que se otorgaron (códigos de driver_pro_benefits).
  const trig = {};
  filas.forEach(f => { const t = [f.primer_pipro_tipo, f.primer_pipro_trigger].filter(Boolean).join(' / ') || 'Sin código'; trig[t] = (trig[t] || 0) + 1; });
  const origen = _rpTop(Object.entries(trig).sort((a, c) => c[1] - a[1])
    .map(([label, value], i) => ({ label: `Tipo / trigger ${label}`, value, color: _RP_SERIES[i % _RP_SERIES.length] })), 5);
  const motivos = _rpTop(st.motivos.map((m, i) => ({ label: m.motivo, value: m.pilotos, color: _RP_SERIES[i % _RP_SERIES.length] })), 5);

  return `<div class="rp-viz-grid">
    ${_rpDonut({ titulo: '🎁 Regalos del mes', nota: 'por mes en que se otorgó', segs: segMeses,
                 centro: _rpNum(k.regalos), centroSub: 'regalos',
                 pie_de: `Valor total regalado: <b>${_rpMoney(k.valor_regalos)}</b>` })}
    ${_rpDonut({ titulo: '🏆 ¿Ganaron el regalo?', segs: [
                   { label: 'Ganaron', value: k.ganaron, color: 'var(--rp-s1)' },
                   { label: 'No ganaron', value: k.no_ganaron, color: 'var(--rp-otros)' }],
                 centro: `${pct(k.ganaron, k.pilotos)}%`, centroSub: 'ganó',
                 pie_de: `<b>Mensaje (por qué ganaron):</b> cumplieron las condiciones — ${_rpH(condTxt)}.` })}
    ${_rpDonut({ titulo: '💳 Estado de pago', segs: _rpSegsEstado(k), centro: _rpNum(k.pilotos), centroSub: 'pilotos',
                 pie_de: `✅ Bien: <b>${_rpNum(k.bien)}</b> · ❌ Mal: <b>${_rpNum(k.mal)}</b>` })}
    ${_rpDonut({ titulo: '💰 Valor de los regalos', segs: [
                   { label: 'Regalos válidos', value: valorBien, color: 'var(--rp-good)' },
                   { label: 'Regalos sin derecho (pérdida)', value: k.valor_perdida, color: 'var(--rp-critical)' }],
                 centro: _rpMoneyCorto(k.valor_regalos), centroSub: 'regalado', fmt: _rpMoney, fmtCorto: _rpMoneyCorto,
                 pie_de: `Total regalado: <b>${_rpMoney(k.valor_regalos)}</b> · sin derecho: <b>${_rpMoney(k.valor_perdida)}</b>` })}
    ${_rpDonut({ titulo: '🧾 Regalos por tipo de beneficio', nota: 'benefit_type_cd / activation_trigger_cd', segs: origen, centro: _rpNum(k.regalos), centroSub: 'regalos' })}
    ${_rpDonut({ titulo: '❌ ¿Por qué no ganaron?', nota: 'menciones · un piloto puede tener varios motivos',
                 segs: motivos, pie: true })}
  </div>`;
}

function _rpFilasPiloto(filas, cols){
  const tope = 1000;
  const html = filas.slice(0, tope).map(f => `<tr>${cols.map(c => `<td style="${_RP_TD};${c.estilo || ''}">${c.fn(f)}</td>`).join('')}</tr>`).join('');
  return { html, nota: filas.length > tope ? `<div style="padding:8px 14px;font-size:11px;color:var(--text3)">Se muestran ${tope} de ${_rpNum(filas.length)} pilotos. El informe gerencial trae todos.</div>` : '' };
}

const _RP_COL = {
  id:      { t: 'ID Piloto', fn: f => `<span style="font-family:monospace;font-size:11px">${_rpH(f.id_driver)}</span>` },
  nombre:  { t: 'Nombre', fn: f => _rpH(f.nombre) },
  ciudad:  { t: 'Ciudad', fn: f => _rpH(f.ciudad) },
  estado:  { t: 'Estado pago', fn: f => _rpBadge(f.estado_pago) },
  obs:     { t: 'Observación', fn: f => _rpH(f.observacion), estilo: 'min-width:320px;white-space:normal' },
  regalo:  { t: 'Valor regalo', fn: f => f.se_le_cargo_pipro === 'REGALADO' ? _rpMoney(f.valor_regalo) : '—', estilo: 'text-align:right;white-space:nowrap' },
  compra:  { t: 'Cobro PiPro', fn: f => _rpH(f.fecha_compra) || '—', estilo: 'white-space:nowrap' },
  fregalo: { t: 'Fecha regalo', fn: f => _rpH(f.fecha_primer_pipro), estilo: 'white-space:nowrap' },
  cargo:   { t: 'Se le cargó', fn: f => _rpH(f.se_le_cargo_pipro) },
  gana:    { t: 'Gana', fn: f => f.gana_pipro === 'SI GANABA' ? '<b style="color:#16a34a">SI</b>' : '<span style="color:var(--text3)">NO</span>' },
};

function _rpVistaPagos(filas, st){
  const k = st.kpis;
  const cols = ['estado', 'id', 'nombre', 'ciudad', 'gana', 'fregalo', 'regalo', 'obs'].map(c => _RP_COL[c]);
  const { html, nota } = _rpFilasPiloto(filas, cols);
  const titulo = _rp.cat === 'mal' ? '❌ Mal pagados' : _rp.cat === 'bien' ? '✅ Bien pagados' : 'Todos los pilotos';
  return `<div class="rp-viz-grid" style="margin-bottom:14px">
      ${_rpDonut({ titulo: '✅❌ Bien vs mal pagados', segs: [
                     { label: '✅ Bien pagados', value: k.bien, color: 'var(--rp-good)' },
                     { label: '❌ Mal pagados', value: k.mal, color: 'var(--rp-critical)' }],
                   centro: `${k.pilotos ? Math.round(k.mal * 100 / k.pilotos) : 0}%`, centroSub: 'mal pagado' })}
      ${_rpDonut({ titulo: '💳 Detalle del estado de pago', segs: _rpSegsEstado(k), centro: _rpNum(k.pilotos), centroSub: 'pilotos',
                   pie_de: `Valor regalado sin derecho: <b>${_rpMoney(k.valor_perdida)}</b>` })}
    </div>
    ${_rpCaja(`${titulo} <span style="font-weight:400;color:var(--text3)">· ${_rpNum(filas.length)} · usá los botones "Pago" para filtrar</span>`, _rpTabla(cols.map(c => c.t), html) + nota)}`;
}

function _rpVistaCiudades(filas, st){
  const rows = st.ciudades.map(c => `<tr style="cursor:pointer" onclick="document.getElementById('rp-ciudad').value=${_rpH(JSON.stringify(c.ciudad === 'Sin ciudad' ? '' : _rpCiudadEtiqueta(c.ciudad)))};rpSetTab('detalle')">
      <td style="${_RP_TD};font-weight:600">${_rpH(c.ciudad)}</td><td style="${_RP_TD};text-align:right">${_rpNum(c.pilotos)}</td>
      <td style="${_RP_TD};text-align:right;color:#16a34a">${_rpNum(c.ganaron)}</td><td style="${_RP_TD};text-align:right">${_rpNum(c.no_ganaron)}</td>
      <td style="${_RP_TD};text-align:right">${_rpNum(c.regalos)}</td><td style="${_RP_TD};text-align:right;color:#16a34a">${_rpNum(c.bien)}</td>
      <td style="${_RP_TD};text-align:right;color:#dc2626">${_rpNum(c.mal)}</td><td style="${_RP_TD};text-align:right;color:#dc2626">${_rpNum(c.mal_pagados)}</td>
      <td style="${_RP_TD};text-align:right;color:#ea580c">${_rpNum(c.no_pagados)}</td><td style="${_RP_TD};text-align:right">${_rpMoney(c.valor_regalos)}</td></tr>`).join('');
  const porCiudad = campo => _rpTop([...st.ciudades].sort((a, b) => b[campo] - a[campo]).filter(c => c[campo] > 0)
    .map((c, i) => ({ label: c.ciudad, value: c[campo], color: _RP_SERIES[i % _RP_SERIES.length] })), 5);
  const k = st.kpis;
  return `<div class="rp-viz-grid" style="margin-bottom:14px">
      ${_rpDonut({ titulo: '🏙️ Pilotos por ciudad', segs: porCiudad('pilotos'), centro: _rpNum(k.pilotos), centroSub: 'pilotos' })}
      ${_rpDonut({ titulo: '🎁 Regalos por ciudad', segs: porCiudad('regalos'), centro: _rpNum(k.regalos), centroSub: 'regalos' })}
      ${_rpDonut({ titulo: '❌ Mal pagados por ciudad', segs: porCiudad('mal'), centro: _rpNum(k.mal), centroSub: 'mal pagados' })}
    </div>
    ${_rpCaja('🏙️ Ciudades <span style="font-weight:400;color:var(--text3)">· clic en una ciudad para ver su detallado</span>',
      _rpTabla(['Ciudad', 'Pilotos', 'Ganaron', 'No ganaron', 'Regalos', 'Bien', 'Mal', 'Regalo sin derecho', 'Bono no pagado', 'Valor regalos'], rows))}`;
}

function _rpVistaObs(filas){
  const orden = ['MAL PAGADO', 'NO PAGADO', 'BIEN PAGADO', 'SIN DERECHO'];
  const cols = ['id', 'nombre', 'ciudad', 'fregalo', 'compra', 'regalo', 'obs'].map(c => _RP_COL[c]);
  return orden.map(estado => {
    const fs = filas.filter(f => f.estado_pago === estado);
    if (!fs.length) return '';
    const { html, nota } = _rpFilasPiloto(fs, cols);
    return _rpCaja(`${_rpBadge(estado)} <span style="margin-left:6px">${_rpNum(fs.length)} pilotos</span>`, _rpTabla(cols.map(c => c.t), html) + nota, 'margin-bottom:14px');
  }).join('') || _rpCaja('📝 Observaciones', _rpTabla(['—'], ''));
}

function _rpVistaDetalle(filas){
  const t = (titulo, fn, estilo) => ({ t: titulo, fn, estilo });
  const cols = [
    _RP_COL.id, _RP_COL.nombre, _RP_COL.ciudad, t('Moneda', f => _rpH(f.moneda)), _RP_COL.estado,
    _RP_COL.gana, t('Fecha regalo', f => _rpH(f.fecha_primer_pipro), 'white-space:nowrap'),
    t('Días regalo', f => f.dias_primer_pipro == null ? '—' : _rpNum(f.dias_primer_pipro), 'text-align:right'),
    t('# Regalos', f => _rpNum(f.n_beneficios), 'text-align:right'),
    t('Tipo / trigger', f => _rpH([f.primer_pipro_tipo, f.primer_pipro_trigger].filter(Boolean).join(' / ') || '—')),
    t('Clasificación', f => _rpH(f.clasificacion)),
    t('Inicio / fin PiPro (perfil)', f => `${_rpH(f.pipro_inicio_perfil) || '—'} → ${_rpH(f.pipro_fin_perfil) || '—'}`, 'white-space:nowrap'),
    t('Registro cuenta', f => _rpH(f.fecha_registro) || '—', 'white-space:nowrap'),
    t('Días registrado', f => f.dias_registrado == null ? '—' : _rpNum(f.dias_registrado), 'text-align:right'),
    t('Activación piloto', f => _rpH(f.activacion_piloto), 'white-space:nowrap'),
    t('1ª activación', f => _rpH(f.primera_activacion_piloto), 'white-space:nowrap'),
    t('2ª activación', f => _rpH(f.segunda_activacion_piloto), 'white-space:nowrap'),
    t('Días activación → regalo', f => f.dias_desde_activacion == null ? '—' : _rpH(f.dias_desde_activacion), 'text-align:right'),
    t('Servicios previos', f => Number(f.servicios_previos) ? `${_rpNum(f.servicios_previos)} (desde ${_rpH(f.primer_servicio_piloto)})` : '0', 'text-align:right;white-space:nowrap'),
    t('Exp. / Susp.', f => `${_rpNum(f.expulsiones_vigentes)} / ${_rpNum(f.suspensiones_vigentes)}`, 'text-align:center'),
    _RP_COL.compra, t('Valor cobrado', f => _rpMoney(f.valor_compra), 'text-align:right;white-space:nowrap'),
    _RP_COL.regalo,
    t('Motivo', f => _rpH(f.gana_pipro === 'SI GANABA' ? f.motivo_gana : f.motivo_no_gana), 'min-width:280px;white-space:normal'),
  ];
  const { html, nota } = _rpFilasPiloto(filas, cols);
  return _rpCaja(`📋 Detallado <span style="font-weight:400;color:var(--text3)">· ${_rpNum(filas.length)} pilotos</span>`, _rpTabla(cols.map(c => c.t), html) + nota);
}

// ── Informe gerencial (Excel) ───────────────────────────────────────────
async function rpExportar(){
  const btn = document.getElementById('rp-btn-excel');
  const prev = btn ? btn.innerHTML : null;
  const p = _rpParams(true);
  if (!p.ids && (!p.desde || !p.hasta)) { alert('Elegí el rango de fechas o ingresá un ID.'); return; }
  try {
    if (btn) { btn.disabled = true; btn.innerHTML = '⏳ Generando…'; }
    const res = await fetch(`${API}/api/regalos_pipro/export?${_rpQS(p)}`, { headers: { 'X-Token': _sesionToken } });
    if (!res.ok) {
      let msg = `HTTP ${res.status}`;
      try { const j = await res.json(); if (j && j.error) msg = j.error; } catch (_) {}
      throw new Error(msg);
    }
    const blob = await res.blob();
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = `control_regalos_pipro_${p.desde}_${p.hasta}.xlsx`;
    document.body.appendChild(a); a.click(); document.body.removeChild(a);
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  } catch (e) {
    alert(`❌ No se pudo generar el informe: ${e.message}`);
  } finally {
    if (btn) { btn.disabled = false; if (prev !== null) btn.innerHTML = prev; }
  }
}
