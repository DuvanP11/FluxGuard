// app/assets/javascripts/pagos_provisiones_claims.js
// ════════════════════════════════════════════════════════════════════════
// PAGOS Y PROVISIONES CLAIMS — provisiones, reclamaciones y PQR por booking.
//
// Vista: view-pagos-provisiones-claims (fly-link Informes). Backend:
// Api::PagosProvisionesClaimsController. La query vive en
// QueriesService::Q_PAGOS_PROVISIONES_CLAIMS.
//
// Tres ventanas de fecha independientes (provisión / claims+PQR / ayuda
// voluntaria) + filtros que se aplican sobre el resultado (insight).
// ════════════════════════════════════════════════════════════════════════

// Orden y nombres exactos de las columnas (los mismos que devuelve /cargar y
// los que usa la query). El primer campo de cada par es la clave de la fila.
const PPC_COLS = [
  ['ID booking',            26],
  ['Mes',                    8],
  ['Fecha referencia',      13],
  ['Ticket PQR web',        22],
  ['Tiene ticket',          12],
  ['Fecha PQR',             12],
  ['Asunto PQR',            40],
  ['Descripcion del ticket',45],
  ['Gestion del agente',    50],
  ['Estado PQR',            18],
  ['Adjunto PQR',           60],
  ['Empresa',               34],
  ['NIT empresa',           18],
  ['ID compañía',           26],
  ['ID usuario',            26],
  ['Nombre usuario',        28],
  ['Documento',             16],
  ['Correo electronico',    30],
  ['Telefono',              16],
  ['Provisionada',          26],
  ['Fecha de provision',    18],
  ['Valor declarado',       18],
  ['Valor provisionado',    18],
  ['Valor pagado',          18],
  ['Fecha de pago',         12],
  ['Agente que pago',       30],
  ['Moneda',                10],
  ['Estado reclamacion',    30],
  ['Observaciones',         60],
];

const _PPC_MONEY = ['Valor declarado', 'Valor provisionado', 'Valor pagado'];
const _PPC_ID    = ['ID booking', 'ID compañía', 'ID usuario', 'NIT empresa', 'Documento', 'Telefono'];

// Valor de la casilla "(Sin pago)" del filtro de mes de pago. Tiene que
// coincidir con SIN_PAGO del controller.
const _PPC_SIN_PAGO = 'sin_pago';

const _ppcState = {
  filas: [], estadisticas: {}, meta: {},
  // Meses de pago: `disponibles` son los que trajo la ÚLTIMA carga sin filtro
  // de mes (si se repoblara con el resultado ya filtrado, la lista se iría
  // achicando a un solo mes y no habría cómo volver). `marcados` es la
  // selección vigente, en 'YYYY-MM'.
  mesesDisponibles: [], mesesMarcados: new Set(), mesesBookings: {},
};

// ── Inicialización: fechas por defecto ───────────────────────────────────
// Solo se elige la ventana de PROVISIONES (mes en curso: 1ro → hoy). Las de
// claims/PQR (-60 días) y ayuda voluntaria las deriva el controller a partir
// de esta, por eso ya no se mandan y no hay inputs para ellas.
(function initFechasPPC(){
  const d = document.getElementById('ppc-desde');
  const h = document.getElementById('ppc-hasta');
  if (!d || !h) return;
  const hoy = new Date();
  const p = n => String(n).padStart(2, '0');
  const iso = dt => `${dt.getFullYear()}-${p(dt.getMonth() + 1)}-${p(dt.getDate())}`;
  const iniMes = new Date(hoy.getFullYear(), hoy.getMonth(), 1);

  d.value = iso(iniMes);
  h.value = iso(hoy);

  // thead construido una sola vez (29 columnas no se escriben a mano en el HTML)
  const thead = document.getElementById('ppc-thead');
  if (thead) {
    thead.innerHTML = '<tr style="background:var(--surface2)">' + PPC_COLS.map(([k]) => {
      const align = _PPC_MONEY.indexOf(k) >= 0 ? 'right' : 'left';
      return `<th style="padding:10px;text-align:${align};font-size:11px;font-weight:700;color:var(--text2)">${_ppcEsc(k)}</th>`;
    }).join('') + '</tr>';
  }
})();

// Presets 7 / 30 / 60 días sobre la ventana de provisiones. El desfase de
// claims/PQR lo mantiene el controller (desde -60 días).
function ppcPreset(dias) {
  const hoy = new Date();
  const p = n => String(n).padStart(2, '0');
  const iso = dt => `${dt.getFullYear()}-${p(dt.getMonth() + 1)}-${p(dt.getDate())}`;
  const desde = new Date(hoy.getTime() - dias * 86400000);

  const s = id => document.getElementById(id);
  if (s('ppc-desde')) s('ppc-desde').value = iso(desde);
  if (s('ppc-hasta')) s('ppc-hasta').value = iso(hoy);
  buscarPagosProvisionesClaims();
}

// ── Búsqueda ─────────────────────────────────────────────────────────────
function _ppcFiltros() {
  const v = id => (document.getElementById(id)?.value || '').trim();
  return {
    desde:        v('ppc-desde'),
    hasta:        v('ppc-hasta'),
    q:            v('ppc-q'),
    asunto:       v('ppc-asunto'),
    empresa:      v('ppc-empresa'),
    tipo_cliente: v('ppc-tipo-cliente'),
    mes_pago:     [..._ppcState.mesesMarcados].sort().join(','),
    provision:    v('ppc-provision'),
    agente:       v('ppc-agente'),
    moneda:       v('ppc-moneda'),
    estado:       v('ppc-estado'),
  };
}

function _ppcQS() {
  const f = _ppcFiltros();
  return Object.keys(f).map(k => `${k}=${encodeURIComponent(f[k])}`).join('&');
}

async function buscarPagosProvisionesClaims() {
  const tbody = document.getElementById('ppc-tbody');
  tbody.innerHTML = '<tr><td colspan="29" style="text-align:center;padding:40px">⏳ Cargando...</td></tr>';
  try {
    const token = _sesionToken || localStorage.getItem('picap_token');
    if (!token) throw new Error('Sin autenticación - recarga la página');
    const res  = await fetch(`/api/pagos_provisiones_claims/cargar?${_ppcQS()}`, { headers: { 'X-Token': token } });
    const data = await safeJson(res);
    if (!data.ok) throw new Error(data.error || 'Error al cargar');

    _ppcState.filas        = data.filas || [];
    _ppcState.estadisticas = data.estadisticas || {};
    _ppcState.meta = {
      truncado:          data.truncado,
      total_sin_truncar: data.total_sin_truncar,
      limite:            data.limite,
    };
    // Los meses con pagos los manda el backend (consulta aparte sobre
    // dataset_ayuda_voluntaria). No se derivan del resultado: ese ya viene
    // recortado por la ventana de provisiones y solo ofrecería el mes visible.
    // Va primero la casilla de los bookings SIN pago (el "(vacías)" de Excel):
    // sin ella, marcar meses dejaba afuera todo lo provisionado sin pagar.
    if (Array.isArray(data.meses_pago)) {
      _ppcState.mesesDisponibles = [_PPC_SIN_PAGO].concat(data.meses_pago.map(m => m.mes).filter(Boolean));
      _ppcState.mesesBookings = {};
      data.meses_pago.forEach(m => { _ppcState.mesesBookings[m.mes] = m.bookings; });
    }

    renderPPC();
  } catch (err) {
    tbody.innerHTML = `<tr><td colspan="29" style="text-align:center;padding:40px;color:var(--red,#dc2626)">❌ ${_ppcEsc(err.message)}</td></tr>`;
  }
}

function renderPPC() {
  const tbody = document.getElementById('ppc-tbody');
  const filas = _ppcState.filas || [];
  const st    = _ppcState.estadisticas || {};

  renderPPCKpis(st);
  renderPPCResumen(st);
  renderPPCAviso();
  renderPPCSelects(filas);

  if (!filas.length) {
    tbody.innerHTML = '<tr><td colspan="29" style="text-align:center;padding:40px;color:var(--text3)">Ningún booking con estos filtros</td></tr>';
  } else {
    const tdL = 'padding:9px;font-size:12px';
    const tdR = 'padding:9px;font-size:12px;text-align:right';
    tbody.innerHTML = filas.map(f => {
      const prov = f['Provisionada'] || '';
      const provColor = prov === 'SI' ? '#15803d'
                      : prov.indexOf('otro mes') >= 0 ? '#b45309' : '';
      const provBg    = prov === 'SI' ? 'rgba(22,163,74,.08)' : '';
      const td = (k) => {
        const estilo = _PPC_MONEY.indexOf(k) >= 0 ? tdR
                     : _PPC_ID.indexOf(k)    >= 0 ? tdL
                     : tdL;
        const val = f[k];
        let html;
        if (_PPC_MONEY.indexOf(k) >= 0) {
          html = (val == null || val === '') ? '<span style="color:var(--text3)">—</span>'
                 : _ppcNum(val, f['Moneda']);
        } else if (_PPC_ID.indexOf(k) >= 0) {
          html = val ? `<code style="font-size:10px;background:var(--surface2);padding:2px 5px;border-radius:4px">${_ppcEsc(val)}</code>` : '';
        } else {
          html = _ppcEsc(val);
        }
        return `<td style="${estilo}">${html}</td>`;
      };
      const estiloProv = provColor ? `color:${provColor};font-weight:700` : '';
      return `<tr style="border-bottom:1px solid var(--border);background:${provBg}">` + PPC_COLS.map(([k]) => {
        if (k === 'Provisionada') {
          return `<td style="${tdL};${estiloProv}">${_ppcEsc(prov)}</td>`;
        }
        return td(k);
      }).join('') + '</tr>';
    }).join('');
  }

  document.getElementById('ppc-total').textContent =
    `${filas.length.toLocaleString('es-CO')} booking${filas.length === 1 ? '' : 's'}`;
  if (typeof scrollXArriba === 'function') { try { scrollXArriba('ppc-tabla-scroll'); } catch (_) {} }
}

function renderPPCKpis(st) {
  const cont = document.getElementById('ppc-kpis');
  if (!cont) return;
  const card = (valor, etiqueta, color) => `
    <div style="background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);padding:16px">
      <div style="font-size:24px;font-weight:700;color:${color || 'var(--text1)'}">${valor}</div>
      <div style="font-size:12px;color:var(--text2);margin-top:4px">${etiqueta}</div>
    </div>`;
  const sinRec = Number((st.por_estado_reclamacion || {})['Sin reclamacion'] || 0);
  cont.innerHTML =
      card(Number(st.total || 0).toLocaleString('es-CO'), 'Bookings en el reporte')
    + card(Number((st.por_provisionada || {})['SI'] || 0).toLocaleString('es-CO'), 'Provisionadas (SI)', '#15803d')
    + card(Number((st.por_provisionada || {})['SI (provisionada en otro mes)'] || 0).toLocaleString('es-CO'), 'Provisionadas en otro mes', '#b45309')
    + card(Number((st.total || 0) - sinRec).toLocaleString('es-CO'), 'Con reclamación', '#2563eb');
}

function renderPPCResumen(st) {
  const cont = document.getElementById('ppc-resumen');
  const body = document.getElementById('ppc-resumen-body');
  if (!cont || !body) return;
  const filas = _ppcState.filas || [];
  if (!filas.length) { cont.style.display = 'none'; return; }
  cont.style.display = 'block';

  const cortes = (titulo, datos) => {
    const entries = Object.entries(datos || {}).filter(([k]) => k !== '—');
    if (!entries.length) return '';
    return `<div>
      <div style="font-size:12px;font-weight:700;color:var(--text2);margin-bottom:6px">${titulo}</div>
      <table style="width:100%;border-collapse:collapse;font-size:11px">
        ${entries.map(([k, n]) => `
          <tr style="border-top:1px solid var(--border)">
            <td style="padding:3px 4px;color:var(--text2)">${_ppcEsc(k)}</td>
            <td style="padding:3px 4px;text-align:right;font-weight:600">${Number(n).toLocaleString('es-CO')}</td>
          </tr>`).join('')}
      </table>
    </div>`;
  };
  const valores = (titulo, datos) => {
    const entries = Object.entries(datos || {}).filter(([k]) => k !== '—' && Number(k) !== 0);
    if (!entries.length) return '';
    return `<div>
      <div style="font-size:12px;font-weight:700;color:var(--text2);margin-bottom:6px">${titulo} <span style="color:var(--text3);font-weight:400">(por moneda)</span></div>
      <table style="width:100%;border-collapse:collapse;font-size:11px">
        ${entries.map(([k, v]) => `
          <tr style="border-top:1px solid var(--border)">
            <td style="padding:3px 4px;color:var(--text2)">${_ppcEsc(k)}</td>
            <td style="padding:3px 4px;text-align:right;font-weight:600">${_ppcNum(v, k)}</td>
          </tr>`).join('')}
      </table>
    </div>`;
  };

  // Estado de la reclamación con su valor provisionado al lado. Se suma sobre
  // las filas en pantalla (las mismas que ve la tabla, con los filtros que
  // haya), por moneda: nunca se suman COP con USD.
  const provPorEstado = {};
  filas.forEach(f => {
    const v = f['Valor provisionado'];
    if (v == null || v === '') return;
    const e = f['Estado reclamacion'] || '—';
    const m = f['Moneda'] || '—';
    provPorEstado[e] = provPorEstado[e] || {};
    provPorEstado[e][m] = (provPorEstado[e][m] || 0) + (Number(v) || 0);
  });
  const cortesConProv = (titulo, datos) => {
    const entries = Object.entries(datos || {}).filter(([k]) => k !== '—');
    if (!entries.length) return '';
    const th = 'padding:3px 4px;font-size:10px;font-weight:600;color:var(--text3)';
    const prov = k => {
      const porMoneda = Object.entries(provPorEstado[k] || {});
      if (!porMoneda.length) return '<span style="color:var(--text3)">—</span>';
      const varias = porMoneda.length > 1;
      return porMoneda.map(([m, v]) => `$ ${_ppcNum(v, m)}${varias ? ` ${_ppcEsc(m)}` : ''}`).join('<br>');
    };
    return `<div>
      <div style="font-size:12px;font-weight:700;color:var(--text2);margin-bottom:6px">${titulo}</div>
      <table style="width:100%;border-collapse:collapse;font-size:11px">
        <tr>
          <td style="${th}"></td>
          <td style="${th};text-align:right">Bookings</td>
          <td style="${th};text-align:right">Valor provisionado</td>
        </tr>
        ${entries.map(([k, n]) => `
          <tr style="border-top:1px solid var(--border)">
            <td style="padding:3px 4px;color:var(--text2)">${_ppcEsc(k)}</td>
            <td style="padding:3px 4px;text-align:right;font-weight:600">${Number(n).toLocaleString('es-CO')}</td>
            <td style="padding:3px 4px;text-align:right;font-weight:600;white-space:nowrap">${prov(k)}</td>
          </tr>`).join('')}
      </table>
    </div>`;
  };

  body.innerHTML =
      cortes('Por mes', st.por_mes)
    + valores('Valor provisionado', st.valor_provisionado_por_moneda)
    + valores('Valor pagado', st.valor_pagado_por_moneda)
    + valores('Valor declarado', st.valor_declarado_por_moneda)
    + cortes('Por moneda', st.por_moneda)
    + cortesConProv('Por estado reclamación', st.por_estado_reclamacion)
    + cortes('Por estado PQR', st.por_estado_pqr)
    + cortes('Por provisión', st.por_provisionada);
}

function renderPPCAviso() {
  const el = document.getElementById('ppc-aviso');
  if (!el) return;
  const m = _ppcState.meta || {};
  const avisos = [];
  if (m.truncado) {
    avisos.push(`Se está mostrando el tope de <strong>${Number(m.limite).toLocaleString('es-CO')}</strong> filas, `
      + `pero con estos filtros hay <strong>${Number(m.total_sin_truncar).toLocaleString('es-CO')}</strong> bookings. `
      + `Ajustá las ventanas de fecha o acotá la búsqueda para ver el resto.`);
  }
  el.innerHTML = avisos.join('<br>');
  el.style.display = avisos.length ? 'block' : 'none';
}

// Moneda y estado: selects poblados con lo que vino en el resultado (la lista
// la conoce el dato, no la repite el front).
function renderPPCSelects(filas) {
  const monedas = [...new Set((filas.map(f => f['Moneda'] || '')).filter(m => m))].sort();
  const estados = [...new Set((filas.map(f => f['Estado reclamacion'] || '')).filter(e => e))].sort();
  const llena = (selId, opciones) => {
    const sel = document.getElementById(selId);
    if (!sel || !opciones.length) return;
    const actual = sel.value;
    sel.innerHTML = `<option value="">${selId === 'ppc-moneda' ? 'Todas' : 'Todos'}</option>` +
      opciones.map(o => `<option value="${_ppcEsc(o)}">${_ppcEsc(o)}</option>`).join('');
    sel.value = actual;
  };
  llena('ppc-moneda', monedas);
  llena('ppc-estado', estados);
  renderPPCMeses();
}

// ── Mes de pago (multiselección estilo filtro de Excel) ──────────────────
// La lista la manda el backend y ya está en _ppcState.mesesDisponibles: son
// TODOS los meses con pagos, no solo los del resultado en pantalla. Elegir un
// mes fuera de la ventana de provisiones sí trae datos, porque el controller
// estira la ventana de ayuda voluntaria para cubrirlo.
function renderPPCMeses() {
  ppcRenderListaMeses();
  ppcActualizarLabelMeses();
}

// 'YYYY-MM' -> 'septiembre de 2026'. El día 1 evita el corrimiento de zona.
function _ppcMesLabel(ym) {
  if (ym === _PPC_SIN_PAGO) return '(Sin pago)';
  const [a, m] = ym.split('-').map(Number);
  const txt = new Date(a, m - 1, 1).toLocaleDateString('es-CO', { month: 'long', year: 'numeric' });
  return txt.charAt(0).toUpperCase() + txt.slice(1);
}

function ppcRenderListaMeses() {
  const cont = document.getElementById('ppc-mes-pago-lista');
  if (!cont) return;
  if (!_ppcState.mesesDisponibles.length) {
    cont.innerHTML = '<div style="padding:10px 4px;font-size:12px;color:var(--text3)">Sin pagos en el resultado actual</div>';
  } else {
    cont.innerHTML = _ppcState.mesesDisponibles.map(ym => `
      <label data-mes="${_ppcEsc(ym)}" data-txt="${_ppcEsc(_ppcMesLabel(ym).toLowerCase())}"
             style="display:flex;align-items:center;gap:8px;padding:5px 4px;cursor:pointer;font-size:12px;color:var(--text1)">
        <input type="checkbox" value="${_ppcEsc(ym)}" ${_ppcState.mesesMarcados.has(ym) ? 'checked' : ''}
               onchange="ppcMarcarMes(this)">
        <span>${_ppcEsc(_ppcMesLabel(ym))}</span>
        <span style="margin-left:auto;color:var(--text3);font-size:11px">${_ppcState.mesesBookings[ym] || ''}</span>
      </label>`).join('');
  }
  ppcSincronizarTodosMeses();
}

function ppcMarcarMes(cb) {
  if (cb.checked) _ppcState.mesesMarcados.add(cb.value);
  else            _ppcState.mesesMarcados.delete(cb.value);
  ppcSincronizarTodosMeses();
  ppcActualizarLabelMeses();
}

// (Seleccionar todo) queda en indeterminado cuando hay selección parcial,
// igual que el filtro de Excel.
function ppcSincronizarTodosMeses() {
  const todos = document.getElementById('ppc-mes-pago-todos');
  if (!todos) return;
  const n = _ppcState.mesesMarcados.size;
  const t = _ppcState.mesesDisponibles.length;
  todos.checked       = t > 0 && n === t;
  todos.indeterminate = n > 0 && n < t;
}

function ppcToggleTodosMeses(cb) {
  _ppcState.mesesMarcados = cb.checked ? new Set(_ppcState.mesesDisponibles) : new Set();
  ppcRenderListaMeses();
  ppcActualizarLabelMeses();
}

function ppcFiltrarListaMeses() {
  const q = (document.getElementById('ppc-mes-pago-buscar')?.value || '').trim().toLowerCase();
  document.querySelectorAll('#ppc-mes-pago-lista label[data-mes]').forEach(el => {
    const txt = el.getAttribute('data-txt') || '';
    el.style.display = (!q || txt.indexOf(q) >= 0 || el.getAttribute('data-mes').indexOf(q) >= 0) ? 'flex' : 'none';
  });
}

// Sin meses marcados = todos, igual que dejar el filtro vacío.
function ppcActualizarLabelMeses() {
  const el = document.getElementById('ppc-mes-pago-label');
  if (!el) return;
  const n = _ppcState.mesesMarcados.size;
  el.textContent = n === 0 ? 'Todos los meses'
                 : n === 1 ? _ppcMesLabel([..._ppcState.mesesMarcados][0])
                 : `${n} meses`;
}

function ppcToggleMesesPanel(ev) {
  if (ev) ev.stopPropagation();
  const panel = document.getElementById('ppc-mes-pago-panel');
  if (!panel) return;
  panel.style.display = panel.style.display === 'block' ? 'none' : 'block';
}

function ppcCerrarMesesPanel() {
  const panel = document.getElementById('ppc-mes-pago-panel');
  if (panel) panel.style.display = 'none';
}

function ppcLimpiarMeses() {
  _ppcState.mesesMarcados = new Set();
  const b = document.getElementById('ppc-mes-pago-buscar');
  if (b) b.value = '';
  ppcRenderListaMeses();
  ppcActualizarLabelMeses();
  ppcFiltrarListaMeses();
  ppcCerrarMesesPanel();
  buscarPagosProvisionesClaims();
}

function ppcAplicarMeses() {
  ppcCerrarMesesPanel();
  buscarPagosProvisionesClaims();
}

// Un clic fuera cierra el panel; dentro no, para poder marcar varios meses.
document.addEventListener('click', function (ev) {
  const wrap = document.getElementById('ppc-mes-pago-wrap');
  if (wrap && !wrap.contains(ev.target)) ppcCerrarMesesPanel();
});

// ── Exportaciones ─────────────────────────────────────────────────────────
async function _ppcDescargar(url, nombre, btnId) {
  const btn  = document.getElementById(btnId);
  const prev = btn ? btn.innerHTML : null;
  try {
    const token = _sesionToken || localStorage.getItem('picap_token');
    if (!token) throw new Error('Sin autenticación - recarga la página');
    if (btn) { btn.disabled = true; btn.innerHTML = '⏳ Generando...'; }
    const res = await fetch(url, { headers: { 'X-Token': token } });
    if (!res.ok) {
      let msg = `HTTP ${res.status}`;
      try { const j = await res.json(); if (j && j.error) msg = j.error; } catch (_) {}
      throw new Error(msg);
    }
    const blob = await res.blob();
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = nombre;
    document.body.appendChild(a); a.click(); document.body.removeChild(a);
    setTimeout(() => URL.revokeObjectURL(a.href), 1000);
  } catch (err) {
    alert(`❌ No se pudo exportar: ${err.message}`);
  } finally {
    if (btn) { btn.disabled = false; if (prev !== null) btn.innerHTML = prev; }
  }
}

function _ppcSufijo() {
  const f = _ppcFiltros();
  return `${f.desde}_${f.hasta}`;
}

function exportPPCCsv() {
  _ppcDescargar(`/api/pagos_provisiones_claims/export_csv?${_ppcQS()}`,
                `pagos_provisiones_claims_${_ppcSufijo()}.csv`, 'ppc-csv-btn');
}

function exportPPCXlsx() {
  _ppcDescargar(`/api/pagos_provisiones_claims/export?${_ppcQS()}`,
                `pagos_provisiones_claims_${_ppcSufijo()}.xlsx`, 'ppc-xlsx-btn');
}

// ── Helpers ───────────────────────────────────────────────────────────────
function _ppcEsc(s) {
  return String(s == null ? '' : s).replace(/[&<>"]/g, m => ({ '&':'&amp;', '<':'&lt;', '>':'&gt;', '"':'&quot;' }[m]));
}

function _ppcNum(v, moneda) {
  if (v == null || v === '') return '—';
  const n = Number(v) || 0;
  const enteras = ['COP','PYG','CLP','NIO'];
  const dec = enteras.indexOf(moneda) >= 0 ? 0 : 2;
  return n.toLocaleString('es-CO', { minimumFractionDigits: dec, maximumFractionDigits: dec });
}