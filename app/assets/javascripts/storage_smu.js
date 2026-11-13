// app/assets/javascripts/storage_smu.js
// ════════════════════════════════════════════════════════════════════════
// STORAGE SMU — facturación de almacenamiento por cliente.
//
// Vista propia view-storage_smu (Informes → Storage → Storage SMU), en
// dashboard.html.erb. SOLO LECTURA: los datos se registran día a día en el
// módulo Bodega Storage SMU (bodega_smu.js → dashboard_bodega_smu). Aquí se
// acumulan por mes (_smuAgregar) y se les aplican las fórmulas de SMU_CONFIG,
// todo en el navegador.
//
// Flujo: MES → leer la Bodega → calcular cada cliente → SINCRONIZAR lo que
// cambió en dashboard_storage_facturacion (de ahí salen el resumen, el Excel y
// el email) → CLIENTE → POSICIONES → [detalle] → TARIFAS → FACTURACIÓN →
// OBSERVACIÓN, sin campos editables. IVA y observación vienen del "cierre del
// mes" de la Bodega (si no hay, el IVA del cliente y la observación automática).
//
// Meses guardados antes de la Bodega: se muestran tal cual se guardaron
// mientras no haya registros en la Bodega para ese cliente y mes.
//
// Regla de negocio: la fuente es el Excel de facturación. Ninguna tarifa se
// inventa: si una posición tiene actividad y no hay regla configurada, se
// muestra "Fórmula pendiente por configurar". Los clientes históricos están
// en SMU_CONFIG.clientes; los nuevos se crean desde Bodega Storage SMU
// (➕ Agregar cliente → dashboard_storage_clientes) y se mezclan por mes con
// _smuClientesDelMes. No hay if por cliente.
// ════════════════════════════════════════════════════════════════════════

const SMU_CONFIG = {
  // Tasa general de IVA (en porcentaje entero para evitar errores de coma
  // flotante: 2.501.750 × 19 / 100 = 475.332,5 → 475.333 exacto).
  ivaPorcentaje: 19,

  // Posiciones comunes. tipo: entero | decimal | monto | numero
  posiciones: [
    { key: 'alistamientos', nombre: 'Alistamientos', tipo: 'entero'  },
    // Estibas y estantes admiten fracciones (1/2 estante = 0,5).
    { key: 'estivas',       nombre: 'Estivas',       tipo: 'decimal' },
    { key: 'estantes',      nombre: 'Estantes',      tipo: 'decimal' },
    { key: 'extras',        nombre: 'Extras',        tipo: 'monto'   },
    { key: 'm2',            nombre: 'M2',            tipo: 'decimal' },
    { key: 'impresiones',   nombre: 'Impresiones',   tipo: 'numero'  },
  ],

  // Reglas de cálculo por concepto (campo `regla`); sin regla = no hay tarifa:
  //   monto                 → el valor digitado en COP es el valor facturado
  //   unitaria              → cantidad × tarifa
  //   tramos                → cantidad × tarifa del tramo en que cae la cantidad
  //                           (toda la cantidad a esa tarifa, como en el Excel:
  //                           SI(Y(cant>=0;cant<=100);cant*1900;SI(...)))
  //   por_m2                → M2 × tarifa (la posición se factura por metros)
  //   referencia            → valor fijo del Excel para esa cantidad exacta;
  //                           otra cantidad queda pendiente (no se extrapola)
  //   negociacion           → precio pactado por cantidad (1 estante, 1/2
  //                           estante…): cantidad exacta, o enteros × precio
  //                           de 1 + la fracción si tiene precio propio
  //   detalle_alistamientos → suma del valor de alistamiento de cada registro
  //   detalle_cross         → suma del valor Cross de cada registro
  //
  // iva: 'incluido' | 'adicional' | null (configurable: el usuario elige).
  // observacion.modo: 'auto' (se genera del cálculo) | 'manual' (texto inicial).
  clientes: {
    pino_minino: {
      nombre: 'Pinominino', kam: 'Pibox - Keeping', ciudad: 'Bogota',
      iva: 'incluido', ivaConfigurable: true,
      referencia: { alistamientos: 0, estivas: 3, estantes: 0, extras: 0, m2: 1.5, impresiones: 0 },
      conceptos: [
        { pos: 'alistamientos' },
        { pos: 'estivas', regla: 'por_m2', tarifa: 280000 },
        { pos: 'estantes' },
        { pos: 'extras', regla: 'monto' },
        { pos: 'impresiones' },
      ],
      observacion: { modo: 'auto' },
    },
    envios_market: {
      nombre: 'Envios Market', kam: 'Pibox - Keeping', ciudad: 'Bogota',
      iva: null, ivaConfigurable: true,
      formulario: 'detalle_alistamientos',
      detalle: { tarifaCross: 2023, tarifasTipo: { Simple: 1369, Especial: 2380 } },
      referencia: { alistamientos: 0, estivas: 0, estantes: 0, extras: 0, m2: 0, impresiones: 0 },
      conceptos: [
        { pos: 'alistamientos', regla: 'detalle_alistamientos' },
        { pos: 'estivas' },
        { pos: 'estantes', regla: 'unitaria', tarifa: 315750 },
        { pos: 'extras', regla: 'detalle_cross' },
        { pos: 'impresiones' },
      ],
      observacion: { modo: 'auto' },
    },
    ambrosia: {
      nombre: 'Ambrosia', kam: 'Pibox - Keeping', ciudad: 'Bogota',
      iva: 'incluido', ivaConfigurable: true,
      referencia: { alistamientos: 0, estivas: 0, estantes: 2, extras: 0, m2: 0, impresiones: 0 },
      conceptos: [
        { pos: 'alistamientos' },
        { pos: 'estivas' },
        { pos: 'estantes', regla: 'referencia', cantidad: 2, valor: 180000 },
        { pos: 'extras', regla: 'monto' },
        { pos: 'impresiones' },
      ],
      observacion: { modo: 'manual', inicial: 'Siempre 560 mil COP antigua negociación' },
    },
    pixi: {
      nombre: 'Pixie', kam: 'Pipe Pibox', ciudad: 'Bogota',
      iva: 'adicional', ivaConfigurable: true,
      referencia: { alistamientos: 968, estivas: 5, estantes: 1, extras: 0, m2: 0, impresiones: 0 },
      conceptos: [
        // Fórmulas del informe manual (STORAGE SMU AGOSTO 2026, fila Pixie).
        { pos: 'alistamientos', regla: 'tramos', tramos: [
            { hasta: 100, tarifa: 1900 }, { hasta: 250, tarifa: 1800 },
            { hasta: 500, tarifa: 1700 }, { hasta: Infinity, tarifa: 1050 } ] },
        { pos: 'estivas',       regla: 'unitaria', tarifa: 259200 },
        { pos: 'estantes',      regla: 'unitaria', tarifa: 189350 },
        { pos: 'extras', regla: 'monto' },
        { pos: 'impresiones' },
      ],
      observacion: { modo: 'manual', inicial: '5 estibas × $246.400 + 1 estante × $180.000 + alistamientos × $1.000 + IVA' },
    },
    cahf: {
      nombre: 'Cahf', kam: 'Jaime Giron', ciudad: 'Bogota',
      iva: 'incluido', ivaConfigurable: true,
      referencia: { alistamientos: 164, estivas: 2, estantes: 0, extras: 0, m2: 0, impresiones: 0 },
      conceptos: [
        // Fórmulas del informe manual (STORAGE SMU AGOSTO 2026, fila Cahf).
        { pos: 'alistamientos', regla: 'tramos', tramos: [
            { hasta: 100, tarifa: 1200 }, { hasta: 250, tarifa: 1100 },
            { hasta: 500, tarifa: 1000 }, { hasta: Infinity, tarifa: 900 } ] },
        { pos: 'estivas',       regla: 'unitaria', tarifa: 190000 },
        { pos: 'estantes' },
        { pos: 'extras', regla: 'monto' },
        { pos: 'impresiones' },
      ],
      observacion: { modo: 'manual', inicial: '133 paquetes × $800, sin IVA quedaría IVA incluido.' },
    },
  },
};

const SMU_PENDIENTE = 'Fórmula pendiente por configurar';
const SMU_ESTADOS = {
  calculado:     { txt: 'Calculado',     cls: 'smu-st-ok'   },
  sin_actividad: { txt: 'Sin actividad', cls: 'smu-st-zero' },
  pendiente:     { txt: 'Pendiente',     cls: 'smu-st-pend' },
  revisar:       { txt: 'Revisar',       cls: 'smu-st-rev'  },
};

// Roles que pueden registrar en la Bodega (espeja Api::BodegaSmuController::ROLES_PERMITIDOS).
const SMU_ROLES_BODEGA = ['admin', 'it_tech', 'operaciones', 'financiero', 'pibox'];

// Posiciones que se SUMAN en el mes; las demás (estivas, estantes, m2) son
// ocupación y valen el último registro del mes que las informe.
const SMU_SUMAN = ['alistamientos', 'extras', 'impresiones'];

// Estado de la pantalla (se reinicia al cambiar de cliente).
let _smu = { cliente: null, fuente: null, calc: null };
// Clientes creados en la Bodega (todas sus versiones de tarifas) y la mezcla
// con SMU_CONFIG.clientes vigente en el mes del filtro.
let _smuExtra = [];
let _smuCfgs = SMU_CONFIG.clientes;
// Lo registrado en la Bodega en el mes del filtro (GET storage_smu/bodega).
let _smuBodega = { mes: '', registros: [], cierres: [], tocados: [] };
// Carga de la Bodega + sincronización del mes en curso (nunca rechaza).
let _smuCarga = Promise.resolve();

// ── Formato Colombia ─────────────────────────────────────────────────────
const _smuEsc = t => String(t ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const _smuCop = v => '$' + Math.round(v).toLocaleString('es-CO') + ' COP';
const _smuNum = v => Number(v).toLocaleString('es-CO', { maximumFractionDigits: 4 });
// AAAA-MM-DD (ClickHouse) → DD/MM/AAAA (formato del detalle y del Excel).
const _smuDmy = iso => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(iso || ''); return m ? `${m[3]}/${m[2]}/${m[1]}` : ''; };

// Lee un valor según el tipo de la posición. Devuelve { ok, v }.
// Vacío cuenta como 0. Decimales con coma (0,5) o punto (0.5).
function _smuParse(txt, tipo){
  const s = String(txt ?? '').trim();
  if (s === '') return { ok: true, v: 0 };
  if (tipo === 'entero') return /^\d+$/.test(s) ? { ok: true, v: parseInt(s, 10) } : { ok: false, v: 0 };
  if (tipo === 'monto'){
    // $ 1.250.000,50 → 1250000.5 (punto = miles, coma = decimales)
    const t = s.replace(/[$\s]|COP/gi, '').replace(/\./g, '');
    return /^\d+(,\d+)?$/.test(t) ? { ok: true, v: parseFloat(t.replace(',', '.')) } : { ok: false, v: 0 };
  }
  const fr = /^(\d+)\s*\/\s*(\d+)$/.exec(s);   // 1/2 → 0,5
  if (fr) return +fr[2] > 0 ? { ok: true, v: +fr[1] / +fr[2] } : { ok: false, v: 0 };
  return /^\d+([.,]\d+)?$/.test(s) ? { ok: true, v: parseFloat(s.replace(',', '.')) } : { ok: false, v: 0 };
}

// ── Clientes creados en la Bodega ───────────────────────────────────────
// Versión de dashboard_storage_clientes → mismo formato de SMU_CONFIG.clientes.
function _smuCfgDesdeExtra(v){
  const conceptos = SMU_CONFIG.posiciones.map(p => {
    const c = (v.conceptos || []).find(x => x.pos === p.key);
    if (!c) return p.key === 'm2' ? null : { pos: p.key };
    return { ...c, tramos: c.tramos && c.tramos.map(t => ({ hasta: t.hasta === null || t.hasta === undefined ? Infinity : +t.hasta, tarifa: +t.tarifa })) };
  }).filter(c => c && (c.pos !== 'm2' || c.regla));
  // Detalle de alistamientos (como Envios Market): tarifa por tipo + Cross por día.
  const det = conceptos.find(c => c.regla === 'detalle_alistamientos');
  return {
    nombre: v.nombre, kam: v.kam, ciudad: v.ciudad,
    iva: v.iva_tratamiento || null, ivaConfigurable: true,
    referencia: Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, 0])),
    conceptos, observacion: { modo: 'auto' },
    ...(det ? { formulario: 'detalle_alistamientos',
                detalle: { tarifaCross: +det.tarifaCross || 0, tarifasTipo: det.tarifasTipo || {} } } : {}),
    personalizado: true, version: v,
  };
}

// Clientes del mes: los de SMU_CONFIG + los creados en la Bodega con la
// versión de tarifas vigente (la de `desde` más reciente ≤ mes). Un cliente
// eliminado desde ese mes no aparece.
function _smuClientesDelMes(extra, mes){
  const vigente = {};
  extra.forEach(v => {
    if (v.desde_mes <= mes && (!vigente[v.cliente_id] || v.desde_mes > vigente[v.cliente_id].desde_mes)) vigente[v.cliente_id] = v;
  });
  const nuevos = Object.values(vigente).filter(v => !Number(v.eliminado))
    .sort((a, b) => a.nombre.localeCompare(b.nombre, 'es'))
    .map(v => [v.cliente_id, _smuCfgDesdeExtra(v)]);
  return { ...SMU_CONFIG.clientes, ...Object.fromEntries(nuevos) };
}

// Rehace las opciones de un <select> de clientes conservando la selección.
function _smuLlenarSelect(sel, cfgs, vacio){
  if (!sel) return;
  const actual = sel.value;
  sel.innerHTML = '';
  if (vacio) sel.add(new Option(vacio, ''));
  Object.entries(cfgs).forEach(([id, c]) => sel.add(new Option(c.nombre + (c.personalizado ? ` · ${c.ciudad}` : ''), id)));
  if (cfgs[actual]) sel.value = actual;
}

// D/M/AAAA o DD/MM/AAAA válida (sin horas), como la escribe el Excel
// (3/08/2026). Acepta / o - como separador. Devuelve Date o null.
function _smuFecha(txt){
  const m = /^(\d{1,2})[\/-](\d{1,2})[\/-](\d{4})$/.exec(String(txt ?? '').trim());
  if (!m) return null;
  const d = new Date(+m[3], +m[2] - 1, +m[1]);
  return (d.getDate() === +m[1] && d.getMonth() === +m[2] - 1) ? d : null;
}

// ── Apertura de la vista (switchView('storage_smu') llama a _smuInit) ────
function _smuInit(){
  smuGuia('smu-guia');
  const sel = document.getElementById('smu-cliente');
  if (sel && sel.options.length <= 1) _smuLlenarSelect(sel, _smuCfgs, 'Seleccionar cliente…');
  // Filtro Mes/Año: por defecto el mes anterior (el que se factura).
  const anioEl = document.getElementById('smu-f-anio');
  if (anioEl && !anioEl.options.length){
    const hoy = new Date().getFullYear();
    for (let a = hoy + 1; a >= 2025; a--) anioEl.add(new Option(a, a));
  }
  if (!_smuMes()){
    const d = new Date(); d.setDate(1); d.setMonth(d.getMonth() - 1);
    document.getElementById('smu-f-mes').value  = String(d.getMonth() + 1).padStart(2, '0');
    document.getElementById('smu-f-anio').value = String(d.getFullYear());
  }
  smuBuscarMes();
}

// Guías (insight) de Storage SMU y Bodega: visibles por defecto; ✕ las oculta
// y lo recuerda en este navegador; 💡 Guía las vuelve a mostrar.
function smuGuia(id, mostrar){
  const caja = document.getElementById(id), btn = document.getElementById(id + '-btn');
  if (mostrar === undefined){
    try { mostrar = localStorage.getItem(id + '_oculta') !== '1'; } catch (e) { mostrar = true; }
  } else {
    try { mostrar ? localStorage.removeItem(id + '_oculta') : localStorage.setItem(id + '_oculta', '1'); } catch (e) {}
  }
  if (caja) caja.style.display = mostrar ? '' : 'none';
  if (btn)  btn.style.display  = mostrar ? 'none' : '';
}
const _smuMes = () => document.getElementById('smu-mes')?.value || '';

function _smuEtiquetaMes(mes){
  const [a, m] = mes.split('-');
  return new Date(+a, +m - 1, 1).toLocaleDateString('es-CO', { month: 'long', year: 'numeric' });
}

// ── Filtro por mes: formulario, resumen, Excel y email usan este mes ────
function smuBuscarMes(){
  const mes = `${document.getElementById('smu-f-anio').value}-${document.getElementById('smu-f-mes').value}`;
  document.getElementById('smu-mes').value = mes;
  const txt = document.getElementById('smu-mes-txt');
  if (txt) txt.value = _smuEtiquetaMes(mes);
  const est = document.getElementById('smu-f-estado');
  if (est) est.textContent = '';
  smuCambiarMes();
}

// Descarga "STORAGE SMU <MES> <AÑO>.xlsx" (misma plantilla del informe manual).
async function smuDescargarExcel(){
  const mes = _smuMes();
  const est = document.getElementById('smu-f-estado');
  const btn = document.getElementById('smu-btn-excel');
  if (!mes) return;
  if (btn) btn.disabled = true;
  if (est){ est.textContent = '⏳ Generando Excel…'; est.className = 'smu-nota'; }
  try {
    await _smuCarga;   // que el Excel salga con lo último de la Bodega
    const resp = await fetch(`${API}/api/storage_smu/excel?mes=${mes}`, { headers: { 'X-Token': _sesionToken } });
    if (!resp.ok){
      const j = await resp.json().catch(() => ({}));
      throw new Error(j.error || `HTTP ${resp.status}`);
    }
    const cd = resp.headers.get('Content-Disposition') || '';
    const m = /filename\*=UTF-8''([^;]+)|filename="?([^";]+)"?/i.exec(cd);
    const nombre = m ? decodeURIComponent(m[1] || m[2]) : `STORAGE SMU ${mes}.xlsx`;
    const url = URL.createObjectURL(await resp.blob());
    const a = Object.assign(document.createElement('a'), { href: url, download: nombre });
    document.body.appendChild(a); a.click(); a.remove();
    URL.revokeObjectURL(url);
    if (est){ est.textContent = `✅ Excel descargado: ${nombre}`; est.className = 'smu-nota smu-ok'; }
  } catch (e) {
    if (est){ est.textContent = '❌ ' + e.message; est.className = 'smu-nota smu-rev'; }
  } finally {
    if (btn) btn.disabled = false;
  }
}

// ── Fuente de los datos: Bodega (o lo guardado antes de la Bodega) ──────
function _smuConcepto(cfg, pos){ return cfg.conceptos.find(c => c.pos === pos); }

// M2 solo aplica a quien factura por metros (regla por_m2 o concepto m2):
// hoy únicamente Pinominino. En los demás clientes el campo no se muestra
// y la posición vale 0.
const _smuUsaM2 = cfg => cfg.conceptos.some(c => c.pos === 'm2' || c.regla === 'por_m2');

// Posiciones que salen del detalle de alistamientos (no se registran a mano).
const _smuPosAuto = cfg => new Set(cfg.conceptos
  .filter(c => c.regla === 'detalle_alistamientos' || c.regla === 'detalle_cross').map(c => c.pos));

// Acumulado del mes de un cliente a partir de sus registros de la Bodega
// (ordenados por fecha). También lo usa bodega_smu.js para mostrar lo que
// verá Storage SMU. No aplica tarifas: solo suma / toma el último valor.
function _smuAgregar(cfg, registros){
  const pos  = Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, 0]));
  const auto = _smuPosAuto(cfg);
  registros.filter(r => r.tipo === 'posiciones').forEach(r => {
    SMU_CONFIG.posiciones.forEach(p => {
      const v = r[p.key];
      if (auto.has(p.key) || v === null || v === undefined) return;
      pos[p.key] = SMU_SUMAN.includes(p.key) ? pos[p.key] + Number(v) : Number(v);
    });
  });
  const filas = registros.filter(r => r.tipo === 'alistamiento').map(r => ({
    recibido: _smuDmy(r.fecha), salida: _smuDmy(r.fecha_salida),
    dias: r.dias === null || r.dias === undefined ? '' : String(r.dias),
    piloto: r.piloto || '', tipo: r.tipo_alistamiento || '', descripcion: r.descripcion || '',
  }));
  return { pos, filas };
}

// Cliente con registros en la Bodega este mes → fuente; null si nunca se tocó.
function _smuFuenteBodega(id){
  if (_smuBodega.mes !== _smuMes() || !_smuBodega.tocados.includes(id)) return null;
  const cfg = _smuCfgs[id];
  const regs = _smuBodega.registros.filter(r => r.cliente_id === id);
  const cierre = _smuBodega.cierres.find(r => r.cliente_id === id);
  if (!regs.length && !cierre) return { vacia: true };
  const { pos, filas } = _smuAgregar(cfg, regs);
  const ultimo = [...regs, ...(cierre ? [cierre] : [])]
    .reduce((a, r) => (!a || r.actualizado_txt > a.actualizado_txt) ? r : a, null);
  return {
    origen: 'bodega', pos, filas,
    iva: (cierre && cierre.iva_tratamiento) || cfg.iva || null,
    observacion: cierre && cierre.observacion ? cierre.observacion : null,
    nota: `${regs.length} registro(s) en la Bodega · última actualización: ${ultimo.usuario || '—'} el ${ultimo.actualizado_txt}.`,
  };
}

// Facturación guardada antes de que existiera la Bodega (meses históricos).
function _smuFuenteGuardada(r){
  let filas = [];
  try { filas = JSON.parse(r.detalle_json || '[]'); } catch (_) {}
  return {
    origen: 'guardado',
    pos: Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, Number(r[p.key]) || 0])),
    filas: Array.isArray(filas) ? filas : [],
    iva: r.iva_tratamiento || null,
    observacion: r.observacion || '',
    nota: `Facturación guardada antes de la Bodega por ${r.usuario || '—'} el ${r.guardado_en}. Si registras este mes en la Bodega, se reemplaza.`,
  };
}

function _smuFuenteVacia(cfg, nota){
  return {
    origen: 'vacio', pos: Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, 0])), filas: [],
    iva: cfg.iva || null, observacion: null, nota,
  };
}

// Evalúa un registro del detalle. valor = null → "Revisar" (tipo vacío o no
// reconocido: nunca se asigna una tarifa por defecto).
function _smuEvaluarFila(f, det){
  const faltan = [];
  if (!_smuFecha(f.recibido)) faltan.push('fecha recibido');
  if (!_smuFecha(f.salida))   faltan.push('fecha salida');
  const dias = _smuParse(f.dias, 'entero');
  if (String(f.dias).trim() === '' || !dias.ok) faltan.push('días');
  if (!String(f.piloto).trim()) faltan.push('piloto');
  const tarifaTipo = det.tarifasTipo[f.tipo];
  if (tarifaTipo === undefined) faltan.push('tipo');
  return {
    completo: faltan.length === 0,
    faltan,
    cross: (dias.ok && String(f.dias).trim() !== '') ? dias.v * det.tarifaCross : null,
    valor: tarifaTipo === undefined ? null : tarifaTipo,
  };
}

// ── Cálculo de tarifas y facturación ────────────────────────────────────
// Devuelve { valor, estado, detalle, obs } para un concepto.
function _smuCalcularConcepto(c, pos, detalle){
  const tarifa = c.tarifa;
  const q = pos[c.pos];
  if (!q.ok) return { valor: 0, estado: 'revisar', detalle: 'Dato no numérico' };
  const cant = q.v;
  switch (c.regla){
    case 'monto':
      return cant > 0 ? { valor: Math.round(cant), estado: 'calculado', detalle: 'Valor registrado', obs: `${c.nombre} ${_smuCop(cant)}` }
                      : { valor: 0, estado: 'sin_actividad' };
    case 'tramos': {
      if (cant <= 0) return { valor: 0, estado: 'sin_actividad' };
      const i = c.tramos.findIndex(t => cant <= t.hasta);
      const t = c.tramos[i];
      const desde = i === 0 ? 0 : c.tramos[i - 1].hasta + 1;
      const rango = t.hasta === Infinity ? `≥ ${_smuNum(desde)}` : `${_smuNum(desde)}–${_smuNum(t.hasta)}`;
      return { valor: cant * t.tarifa, estado: 'calculado',
               detalle: `${_smuNum(cant)} × ${_smuCop(t.tarifa)} (tramo ${rango})`,
               obs: `${_smuNum(cant)} ${c.nombre.toLowerCase()} × ${_smuCop(t.tarifa)} = ${_smuCop(cant * t.tarifa)}` };
    }
    case 'unitaria':
      return cant > 0 ? { valor: cant * tarifa, estado: 'calculado',
                          detalle: `${_smuNum(cant)} × ${_smuCop(tarifa)}`,
                          obs: `${_smuNum(cant)} ${c.nombre.toLowerCase()} × ${_smuCop(tarifa)} = ${_smuCop(cant * tarifa)}` }
                      : { valor: 0, estado: 'sin_actividad' };
    case 'por_m2': {
      const m2 = pos.m2;
      if (!m2.ok) return { valor: 0, estado: 'revisar', detalle: 'M2 no numérico' };
      if (m2.v > 0) return { valor: Math.round(m2.v * tarifa), estado: 'calculado',
        detalle: `${_smuNum(m2.v)} M2 × ${_smuCop(tarifa)}`,
        obs: `${_smuNum(m2.v)} M2 × ${_smuCop(tarifa)} = ${_smuCop(m2.v * tarifa)}` };
      return cant > 0 ? { valor: 0, estado: 'revisar', detalle: `${c.nombre} con cantidad pero sin M2` }
                      : { valor: 0, estado: 'sin_actividad' };
    }
    case 'negociacion': {
      if (cant <= 0) return { valor: 0, estado: 'sin_actividad' };
      const r = _smuNegociar(cant, c.opciones || []);
      if (!r) return { valor: 0, estado: 'pendiente',
        detalle: `Sin negociación para ${_smuNum(cant)}: ${(c.opciones || []).map(o => `${_smuNum(o.cantidad)} → ${_smuCop(o.tarifa)}`).join(' · ')}` };
      return { valor: r.valor, estado: 'calculado', detalle: r.txt, obs: `${c.nombre}: ${r.txt}` };
    }
    case 'referencia':
      if (cant === 0) return { valor: 0, estado: 'sin_actividad' };
      if (cant === c.cantidad) return { valor: c.valor, estado: 'calculado', detalle: `Valor de referencia Excel (${_smuNum(c.cantidad)})` };
      return { valor: 0, estado: 'pendiente',
        detalle: `Referencia Excel: ${_smuNum(c.cantidad)} → ${_smuCop(c.valor)}` };
    case 'detalle_alistamientos':
    case 'detalle_cross': {
      const esCross = c.regla === 'detalle_cross';
      const validas = detalle.filter(d => d.completo);
      const incompletas = detalle.length - validas.length;
      const valor = validas.reduce((s, d) => s + (esCross ? d.cross : d.valor), 0);
      if (!detalle.length) return { valor: 0, estado: 'sin_actividad', cant: 0 };
      const txt = esCross ? `Suma Cross de ${validas.length} registro(s)` : `${validas.length} registro(s) válidos`;
      return { valor, cant: validas.length, estado: incompletas ? 'revisar' : 'calculado',
        detalle: txt + (incompletas ? ` · ${incompletas} incompleto(s)` : ''),
        obs: esCross ? `Cross ${_smuCop(valor)}` : `${validas.length} alistamientos = ${_smuCop(valor)}` };
    }
    default:
      return cant > 0 ? { valor: 0, estado: 'pendiente', detalle: 'Sin tarifa configurada para este cliente' }
                      : { valor: 0, estado: 'sin_actividad' };
  }
}

// Precio pactado para una cantidad: la negociación exacta (1/2 estante →
// $199.100) o, si no la hay, enteros × precio de 1 + la fracción con su propio
// precio (1,5 estantes = 1 × $331.850 + 1/2 → $199.100). null = sin regla
// para esa cantidad (queda "Pendiente"; no se extrapola).
function _smuNegociar(cant, opciones){
  const igual = (a, b) => Math.abs(a - b) < 1e-6;
  const exacta = opciones.find(o => igual(+o.cantidad, cant));
  if (exacta) return { valor: +exacta.tarifa, txt: `${_smuNum(cant)} → ${_smuCop(exacta.tarifa)}` };
  const uno = opciones.find(o => igual(+o.cantidad, 1));
  if (!uno) return null;
  const enteros = Math.floor(cant + 1e-9);
  const resto = +(cant - enteros).toFixed(6);
  let valor = enteros * uno.tarifa;
  const partes = [`${enteros} × ${_smuCop(uno.tarifa)}`];
  if (resto > 1e-6){
    const fr = opciones.find(o => igual(+o.cantidad, resto));
    if (!fr) return null;
    valor += +fr.tarifa;
    partes.push(`${_smuNum(resto)} → ${_smuCop(fr.tarifa)}`);
  }
  return { valor, txt: partes.join(' + ') };
}

// Facturación de un cliente a partir de su fuente. Sin DOM: lo usan la
// vista y la sincronización del mes.
function _smuCalcular(cfg, fuente){
  const pos = Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, { ok: true, v: Number(fuente.pos[p.key]) || 0 }]));
  const detalle = cfg.formulario === 'detalle_alistamientos' ? fuente.filas.map(f => _smuEvaluarFila(f, cfg.detalle)) : [];

  const nombres = Object.fromEntries(SMU_CONFIG.posiciones.map(p => [p.key, p.nombre]));
  const conceptos = cfg.conceptos.map(c => {
    const r = _smuCalcularConcepto({ ...c, nombre: nombres[c.pos] }, pos, detalle);
    // Tipo y proceso del alistamiento (clientes creados en la Bodega).
    const extra = [c.tipo, c.proceso].filter(Boolean).join(' — ');
    return { ...r, pos: c.pos, nombre: nombres[c.pos], detalle: [r.detalle, extra].filter(Boolean).join(' · ') };
  });

  // Posiciones automáticas: alistamientos = registros válidos, extras = Cross.
  conceptos.forEach(c => {
    const regla = (_smuConcepto(cfg, c.pos) || {}).regla;
    if (regla === 'detalle_alistamientos') pos[c.pos] = { ok: true, v: c.cant ?? 0 };
    if (regla === 'detalle_cross')         pos[c.pos] = { ok: true, v: c.valor };
  });

  // FACTURACIÓN: solo suman los conceptos calculados.
  const base = conceptos.filter(c => c.estado === 'calculado' || c.estado === 'revisar')
                        .reduce((s, c) => s + c.valor, 0);
  const problemas = conceptos.filter(c => c.estado === 'pendiente' || c.estado === 'revisar');
  const p = SMU_CONFIG.ivaPorcentaje;
  let fact = null;
  if (fuente.iva === 'incluido'){
    const subtotal = Math.round(base * 100 / (100 + p));
    fact = { subtotal, iva: base - subtotal, total: base };
  } else if (fuente.iva === 'adicional'){
    const iva = Math.round(base * p / 100);
    fact = { subtotal: base, iva, total: base + iva };
  }

  // Observación: la del cierre en la Bodega; si no hay, la automática (o la
  // inicial del cliente), como antes.
  let obs = fuente.observacion;
  if (obs === null || obs === undefined){
    if (cfg.observacion.modo === 'auto'){
      const partes = conceptos.filter(c => c.estado === 'calculado' && c.obs).map(c => c.obs);
      const ivaTxt = fuente.iva === 'incluido' ? 'IVA incluido.' : fuente.iva === 'adicional' ? 'IVA adicional.' : '';
      obs = partes.length ? `${partes.join(' + ')}. ${ivaTxt}`.trim() : '';
    } else {
      obs = cfg.observacion.inicial || '';
    }
  }
  return { pos, detalle, conceptos, base, fact, problemas, iva: fuente.iva, obs };
}

// Fila de dashboard_storage_facturacion para un cliente (POST sincronizar).
function _smuPayload(id, cfg, fuente, calc){
  const f = calc.fact;
  return {
    cliente_id: id, cliente: cfg.nombre, kam: cfg.kam, ciudad: cfg.ciudad,
    posiciones: Object.fromEntries(Object.entries(calc.pos).map(([k, q]) => [k, q.v])),
    iva_tratamiento: calc.iva || '', iva_porcentaje: SMU_CONFIG.ivaPorcentaje,
    total_tarifas: calc.base, subtotal: f ? f.subtotal : 0, iva: f ? f.iva : 0, total: f ? f.total : 0,
    estado: f && !calc.problemas.length ? 'completa' : 'incompleta',
    observacion: calc.obs,
    tarifas: calc.conceptos.map(x => ({ pos: x.pos, nombre: x.nombre, valor: x.valor, estado: x.estado, detalle: x.detalle || '' })),
    detalle: cfg.formulario === 'detalle_alistamientos' ? fuente.filas : [],
  };
}

// ── Mes: lee la Bodega, recalcula y sincroniza; luego pinta ─────────────
function smuCambiarMes(){
  const mes = _smuMes();
  if (!mes) return;
  _smuCarga = _smuCargarBodega(mes);
  _smuCarga.then(() => {
    if (_smuMes() !== mes) return;
    smuCargarResumen();
    if (_smu.cliente) smuSeleccionarCliente();
  });
}

async function _smuCargarBodega(mes){
  const est = document.getElementById('smu-f-estado');
  _smuBodega = { mes, registros: [], cierres: [], tocados: [] };
  if (est){ est.textContent = '⏳ Leyendo la Bodega…'; est.className = 'smu-nota'; }
  try {
    const [j, cl] = await Promise.all([_smuApi(`bodega?mes=${mes}`), _smuApi('clientes')]);
    if (_smuMes() !== mes) return;
    _smuExtra = cl.clientes || [];
    _smuCfgs = _smuClientesDelMes(_smuExtra, mes);
    _smuLlenarSelect(document.getElementById('smu-cliente'), _smuCfgs, 'Seleccionar cliente…');
    _smuBodega = { mes, registros: j.registros || [], cierres: j.cierres || [], tocados: j.tocados || [] };
    const filas = [], quitar = [];
    _smuBodega.tocados.forEach(id => {
      const cfg = _smuCfgs[id];
      if (!cfg) return;
      const fuente = _smuFuenteBodega(id);
      if (fuente.vacia){ quitar.push(id); return; }
      filas.push(_smuPayload(id, cfg, fuente, _smuCalcular(cfg, fuente)));
    });
    let actualizados = [];
    if (filas.length || quitar.length){
      actualizados = (await _smuApi('sincronizar', { method: 'POST', body: JSON.stringify({ mes, filas, quitar }) })).actualizados || [];
    }
    if (est && _smuMes() === mes){
      est.textContent = actualizados.length ? `↻ ${actualizados.length} cliente(s) actualizados desde la Bodega` : '';
      est.className = 'smu-nota smu-ok';
    }
  } catch (e) {
    if (est && _smuMes() === mes){ est.textContent = '❌ No se pudo leer la Bodega: ' + e.message; est.className = 'smu-nota smu-rev'; }
  }
}

// ── Cliente: solo lectura ───────────────────────────────────────────────
async function smuSeleccionarCliente(){
  const id = document.getElementById('smu-cliente').value;
  const cfg = _smuCfgs[id];
  _smu = { cliente: id || null, fuente: null, calc: null };
  document.getElementById('smu-kam').value    = cfg ? cfg.kam : '';
  document.getElementById('smu-ciudad').value = cfg ? cfg.ciudad : '';
  const cuerpo = document.getElementById('smu-cuerpo');
  if (!cfg){ cuerpo.innerHTML = ''; return; }
  cuerpo.innerHTML = '<div class="smu-nota">Cargando…</div>';

  const mes = _smuMes();
  await _smuCarga;
  if (_smu.cliente !== id || _smuMes() !== mes) return;   // el usuario ya cambió de cliente/mes
  let fuente = _smuFuenteBodega(id);
  if (!fuente){
    let r = null;
    try { r = (await _smuApi(`registro?cliente_id=${encodeURIComponent(id)}&mes=${mes}`)).registro; } catch (_) {}
    if (_smu.cliente !== id || _smuMes() !== mes) return;
    fuente = r ? _smuFuenteGuardada(r) : _smuFuenteVacia(cfg, 'Sin registros en la Bodega para este mes.');
  } else if (fuente.vacia){
    fuente = _smuFuenteVacia(cfg, 'Todo lo registrado en la Bodega para este mes fue eliminado.');
  }
  _smu.fuente = fuente;
  _smu.calc = _smuCalcular(cfg, fuente);
  cuerpo.innerHTML = _smuHtmlOrigen(fuente) + _smuHtmlPosiciones(cfg, _smu.calc) +
    _smuHtmlDetalle(cfg, fuente, _smu.calc) + _smuHtmlResultado(cfg, _smu.calc) + _smuHtmlObservacion(_smu.calc);
}

function _smuHtmlOrigen(fuente){
  const puedeBodega = SMU_ROLES_BODEGA.includes(_sesionRol);
  const ir = puedeBodega ? ` <button class="search-btn" onclick="switchView('bodega_smu')">Ir a Bodega Storage SMU</button>` : '';
  return `<div class="smu-aviso smu-solo-lectura">🔒 <b>Solo lectura.</b> La información de Storage SMU se registra,
      corrige o elimina en <b>Bodega Storage SMU</b>.${ir}
      <div class="smu-nota" style="margin:4px 0 0">${_smuEsc(fuente.nota || '')}</div></div>`;
}

function _smuHtmlPosiciones(cfg, calc){
  const auto = _smuPosAuto(cfg);
  const celdas = SMU_CONFIG.posiciones.filter(p => p.key !== 'm2' || _smuUsaM2(cfg)).map(p => {
    const v = calc.pos[p.key].v;
    const txt = p.tipo === 'monto' ? _smuCop(v) : _smuNum(v);
    return `<label class="smu-campo">
        <span>${p.nombre}${auto.has(p.key) ? ' <em>(del detalle)</em>' : ''}</span>
        <input type="text" value="${_smuEsc(txt)}" readonly class="smu-auto">
      </label>`;
  }).join('');
  return `<div class="smu-seccion"><div class="smu-titulo">POSICIONES</div>
    <div class="smu-nota">Acumulado del mes en la Bodega: alistamientos, extras e impresiones se suman; estivas, estantes y M2 toman el último valor registrado.</div>
    <div class="smu-grid-pos">${celdas}</div></div>`;
}

// ── Detalle de alistamientos (Envios Market), solo lectura ──────────────
function _smuHtmlDetalle(cfg, fuente, calc){
  if (cfg.formulario !== 'detalle_alistamientos') return '';
  if (!fuente.filas.length){
    return `<div class="smu-seccion"><div class="smu-titulo">DETALLE DE ALISTAMIENTOS</div>
      <div class="smu-nota">Sin alistamientos registrados en el mes.</div></div>`;
  }
  const filas = fuente.filas.map((f, i) => {
    const d = calc.detalle[i];
    return `<tr>
      <td>${i + 1}</td><td>${_smuEsc(f.recibido)}</td><td>${_smuEsc(f.salida) || '—'}</td>
      <td class="smu-num">${_smuEsc(f.dias)}</td><td>${_smuEsc(f.piloto)}</td><td>${_smuEsc(f.tipo)}</td>
      <td>${_smuEsc(f.descripcion)}</td>
      <td class="smu-num">${d.cross === null ? '—' : _smuCop(d.cross)}</td>
      <td class="smu-num">${d.valor === null ? '<b class="smu-rev">Revisar</b>' : _smuCop(d.valor)}</td>
      <td>${d.completo ? '<span class="smu-st smu-st-ok">Completo</span>'
        : `<span class="smu-st smu-st-rev" title="Falta: ${_smuEsc(d.faltan.join(', '))}">Incompleto</span>`}</td>
    </tr>`;
  }).join('');
  return `<div class="smu-seccion"><div class="smu-titulo">DETALLE DE ALISTAMIENTOS</div>
    <div class="smu-tabla-wrap"><table class="smu-tabla">
    <thead><tr><th>#</th><th>Fecha recibido</th><th>Fecha salida</th><th class="smu-num">Días</th><th>Piloto</th>
      <th>Tipo</th><th>Cantidad / descripción</th><th class="smu-num">Valor Cross</th><th class="smu-num">Valor alistamiento</th><th>Estado</th></tr></thead>
    <tbody>${filas}</tbody></table></div></div>`;
}

function _smuHtmlResultado(cfg, calc){
  const p = SMU_CONFIG.ivaPorcentaje;
  const filasTarifa = calc.conceptos.map(c => {
    const st = SMU_ESTADOS[c.estado];
    const valor = c.estado === 'pendiente' ? `<span class="smu-pend">${SMU_PENDIENTE}</span>` : _smuCop(c.valor);
    return `<tr><td>${c.nombre}</td><td class="smu-num">${valor}</td>
      <td><span class="smu-st ${st.cls}">${st.txt}</span></td>
      <td class="smu-det">${_smuEsc(c.detalle || '')}</td></tr>`;
  }).join('');
  const ivaTxt = { incluido: 'IVA incluido', adicional: 'IVA adicional' }[calc.iva] || 'Sin definir';
  const aviso = calc.problemas.length
    ? `<div class="smu-aviso">⚠️ Facturación incompleta: ${calc.problemas.map(c => `<b>${c.nombre}</b> (${SMU_ESTADOS[c.estado].txt.toLowerCase()})`).join(', ')}. Corrígelo en la Bodega.</div>`
    : '';
  const f = calc.fact;
  return `
    <div class="smu-seccion"><div class="smu-titulo">TARIFAS</div>
      <div class="smu-tabla-wrap"><table class="smu-tabla">
        <thead><tr><th>Posición</th><th class="smu-num">Valor</th><th>Estado</th><th>Detalle</th></tr></thead>
        <tbody>${filasTarifa}</tbody>
        <tfoot><tr><td>Total tarifas</td><td class="smu-num">${_smuCop(calc.base)}</td><td colspan="2"></td></tr></tfoot>
      </table></div></div>
    <div class="smu-seccion"><div class="smu-titulo">FACTURACIÓN</div>
      <div class="smu-fila-ctrl"><label>Tratamiento IVA (${p}%):</label><b>${ivaTxt}</b></div>
      ${aviso}
      ${f ? `<table class="smu-tabla smu-fact">
          <tr><td>Subtotal</td><td class="smu-num">${_smuCop(f.subtotal)}</td></tr>
          <tr><td>IVA ${p}%</td><td class="smu-num">${_smuCop(f.iva)}</td></tr>
          <tr class="smu-total"><td>Total</td><td class="smu-num">${_smuCop(f.total)}</td></tr>
        </table>`
        : '<div class="smu-aviso smu-rev">Revisar: define el tratamiento de IVA del mes en Bodega Storage SMU (Cierre del mes).</div>'}
    </div>`;
}

function _smuHtmlObservacion(calc){
  return `<div class="smu-seccion"><div class="smu-titulo">OBSERVACIÓN</div>
    <textarea rows="2" readonly class="smu-auto">${_smuEsc(calc.obs)}</textarea></div>`;
}

// ── API (Api::StorageSmuController) ─────────────────────────────────────
async function _smuApi(ruta, opts = {}){
  const resp = await fetch(`${API}/api/storage_smu/${ruta}`, {
    ...opts,
    headers: { 'X-Token': _sesionToken, 'Content-Type': 'application/json', ...(opts.headers || {}) },
  });
  const j = await resp.json().catch(() => ({ ok: false, error: `HTTP ${resp.status}` }));
  if (!resp.ok || !j.ok) throw new Error(j.error || `HTTP ${resp.status}`);
  return j;
}

// ── Resumen del mes: lo sincronizado, agrupado como el Excel ────────────
async function smuCargarResumen(){
  const cont = document.getElementById('smu-resumen');
  const mes = _smuMes();
  if (!cont || !mes) return;
  const etiqueta = _smuEtiquetaMes(mes);
  const lbl = document.getElementById('smu-resumen-mes');
  if (lbl) lbl.textContent = '· ' + etiqueta;
  cont.innerHTML = '<div class="smu-nota">Cargando…</div>';
  let j;
  try { j = await _smuApi(`resumen?mes=${mes}`); }
  catch (e) { cont.innerHTML = `<div class="smu-aviso smu-rev">No se pudo cargar el resumen: ${_smuEsc(e.message)}</div>`; return; }
  if (_smuMes() !== mes) return;
  if (!j.filas.length){
    cont.innerHTML = `<div class="smu-nota">Aún no hay información para ${etiqueta}. Se registra en Bodega Storage SMU.</div>`;
    return;
  }
  const P = SMU_CONFIG.posiciones;
  const pos = (f, p) => p.tipo === 'monto' ? _smuCop(f[p.key]) : _smuNum(f[p.key]);
  const ivaTxt = { incluido: 'IVA incluido', adicional: 'IVA adicional' };
  const suma = k => j.filas.reduce((s, f) => s + (Number(f[k]) || 0), 0);
  const filas = j.filas.map(f => `<tr class="smu-res-fila" title="Ver ${_smuEsc(f.cliente)}" onclick="smuAbrirGuardado('${_smuEsc(f.cliente_id)}')">
      <td><b>${_smuEsc(f.cliente)}</b></td><td>${_smuEsc(f.kam)}</td><td>${_smuEsc(f.ciudad)}</td>
      ${P.map(p => `<td class="smu-num smu-g-pos">${pos(f, p)}</td>`).join('')}
      <td class="smu-num smu-g-fac">${_smuCop(f.subtotal)}</td><td class="smu-num smu-g-fac">${_smuCop(f.iva)}</td>
      <td class="smu-num smu-g-fac"><b>${_smuCop(f.total)}</b></td>
      <td>${ivaTxt[f.iva_tratamiento] || '—'}</td>
      <td>${f.estado === 'completa' ? '<span class="smu-st smu-st-ok">Completa</span>' : '<span class="smu-st smu-st-rev">Incompleta</span>'}</td>
      <td class="smu-res-obs">${_smuEsc(f.observacion)}</td>
      <td class="smu-det">${_smuEsc(f.usuario)}<br>${_smuEsc(f.guardado_en)}</td>
    </tr>`).join('');
  cont.innerHTML = `<div class="smu-tabla-wrap"><table class="smu-tabla smu-resumen">
    <thead>
      <tr class="smu-grupos"><th colspan="3"></th><th colspan="${P.length}" class="smu-g-pos">Posiciones</th>
        <th colspan="3" class="smu-g-fac">Facturación</th><th>IVA</th><th></th><th>Observación</th><th></th></tr>
      <tr><th>Cliente</th><th>KAM</th><th>Ciudad</th>${P.map(p => `<th class="smu-num">${p.nombre}</th>`).join('')}
        <th class="smu-num">Subtotal</th><th class="smu-num">IVA ${SMU_CONFIG.ivaPorcentaje}%</th><th class="smu-num">Total</th>
        <th>Tratamiento</th><th>Estado</th><th>Observación</th><th>Actualizado</th></tr>
    </thead>
    <tbody>${filas}</tbody>
    <tfoot><tr><td colspan="${3 + P.length}">Total ${etiqueta} (${j.filas.length} cliente(s))</td>
      <td class="smu-num">${_smuCop(suma('subtotal'))}</td><td class="smu-num">${_smuCop(suma('iva'))}</td>
      <td class="smu-num">${_smuCop(suma('total'))}</td><td colspan="4"></td></tr></tfoot>
  </table></div>
  <div class="smu-nota" style="margin-top:6px">Haz clic en un cliente para ver su detalle (solo lectura).</div>`;
}

function smuAbrirGuardado(clienteId){
  const sel = document.getElementById('smu-cliente');
  if (!sel || !_smuCfgs[clienteId]) return;
  sel.value = clienteId;
  smuSeleccionarCliente();
  document.getElementById('smu-panel')?.scrollIntoView({ behavior: 'smooth', block: 'start' });
}
