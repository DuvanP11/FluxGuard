// app/assets/javascripts/bodega_smu.js
// ════════════════════════════════════════════════════════════════════════
// BODEGA STORAGE SMU — registro diario (manual) de la bodega por cliente.
//
// Vista view-bodega_smu (ítem propio del sidebar), en dashboard.html.erb.
// Es la ÚNICA puerta para agregar, corregir o eliminar la información que ve
// Informes → Storage SMU: allá todo es solo lectura y allá viven las fórmulas
// (storage_smu.js). Aquí no se calcula ninguna tarifa.
//
// Qué se registra (Api::BodegaSmuController → dashboard_bodega_smu):
//   · Posiciones del día: alistamientos, extras e impresiones (se suman en el
//     mes) y estivas, estantes y M2 (ocupación: vale el último registro).
//   · Alistamiento con detalle (clientes con formulario detalle_alistamientos,
//     hoy Envios Market): recibido, salida, piloto, tipo y descripción. Los
//     días se calculan solos (salida − recibido + 1).
//   · Cierre del mes: tratamiento de IVA y observación.
//   · Clientes nuevos (➕ Agregar cliente): nombre, KAM, ciudad, IVA y sus
//     tarifas (alistamientos por rangos o con detalle por paquete, estibas y
//     estantes por negociación, extras en COP), vigentes desde un mes →
//     dashboard_storage_clientes. Storage SMU los factura con
//     esas tarifas. Los clientes históricos (SMU_CONFIG) no se editan aquí.
//
// Reutiliza SMU_CONFIG, _smuAgregar, _smuParse y los formatos de storage_smu.js.
// ════════════════════════════════════════════════════════════════════════

// Estado: mes y cliente del filtro, registros cargados y registro en edición.
let _bsm = { mes: '', cliente: '', registros: [], cierre: null, editId: null, tipo: 'posiciones' };

// Clientes creados en la Bodega (todas las versiones) y clientes del mes del filtro.
let _bsmExtra = null;
let _bsmCfgs = SMU_CONFIG.clientes;

const _bsmCfg = () => _bsmCfgs[_bsm.cliente];
const _bsmUsaDetalle = cfg => !!cfg && cfg.formulario === 'detalle_alistamientos';
// Posiciones que se registran a mano para el cliente (sin M2 si no factura por
// metros; sin las que salen del detalle de alistamientos).
const _bsmPosiciones = cfg => SMU_CONFIG.posiciones.filter(p =>
  (p.key !== 'm2' || _smuUsaM2(cfg)) && !_smuPosAuto(cfg).has(p.key));
const _bsmIsoHoy = () => { const d = new Date(); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; };
const _bsmUltimoDia = mes => { const [a, m] = mes.split('-'); return `${mes}-${String(new Date(+a, +m, 0).getDate()).padStart(2, '0')}`; };

// ── Apertura (switchView('bodega_smu') llama a _bsmInit) ────────────────
async function _bsmInit(){
  smuGuia('bsm-guia');
  if (_bsmExtra === null) await _bsmCargarClientes();
  const anioEl = document.getElementById('bsm-f-anio');
  if (anioEl && !anioEl.options.length){
    const hoy = new Date().getFullYear();
    for (let a = hoy + 1; a >= 2025; a--) anioEl.add(new Option(a, a));
  }
  if (!_bsm.mes){
    // Por defecto el mes en curso: se registra a diario.
    const d = new Date();
    document.getElementById('bsm-f-mes').value  = String(d.getMonth() + 1).padStart(2, '0');
    document.getElementById('bsm-f-anio').value = String(d.getFullYear());
  }
  bsmBuscar();
}

function bsmBuscar(){
  _bsm.mes = `${document.getElementById('bsm-f-anio').value}-${document.getElementById('bsm-f-mes').value}`;
  _bsmCfgs = _smuClientesDelMes(_bsmExtra || [], _bsm.mes);
  const sel = document.getElementById('bsm-f-cliente');
  _smuLlenarSelect(sel, _bsmCfgs);
  _bsm.cliente = sel.value;
  const cfg = _bsmCfg();
  const btnEd = document.getElementById('bsm-btn-editar-cliente');
  if (btnEd) btnEd.style.display = cfg && cfg.personalizado ? '' : 'none';
  document.getElementById('bsm-kam').value    = cfg ? cfg.kam : '';
  document.getElementById('bsm-ciudad').value = cfg ? cfg.ciudad : '';
  _bsm.registros = []; _bsm.cierre = null;
  _bsm.tipo = 'posiciones';
  bsmCancelarEdicion();
  _bsmCargar();
}

// ── API (Api::BodegaSmuController) ──────────────────────────────────────
async function _bsmApi(ruta, opts = {}){
  const resp = await fetch(`${API}/api/bodega_smu/${ruta}`, {
    ...opts,
    headers: { 'X-Token': _sesionToken, 'Content-Type': 'application/json', ...(opts.headers || {}) },
  });
  const j = await resp.json().catch(() => ({ ok: false, error: `HTTP ${resp.status}` }));
  if (!resp.ok || !j.ok) throw new Error(j.error || `HTTP ${resp.status}`);
  return j;
}

function _bsmEstado(id, txt, cls = ''){
  const e = document.getElementById(id);
  if (e){ e.textContent = txt; e.className = 'smu-nota ' + cls; }
}

async function _bsmCargar(){
  const { mes, cliente } = _bsm;
  const cont = document.getElementById('bsm-registros');
  if (!cliente || !mes) return;
  cont.innerHTML = '<div class="smu-nota">Cargando…</div>';
  let j;
  try { j = await _bsmApi(`mes?mes=${mes}&cliente_id=${encodeURIComponent(cliente)}`); }
  catch (e) { cont.innerHTML = `<div class="smu-aviso smu-rev">No se pudo cargar la Bodega: ${_smuEsc(e.message)}</div>`; return; }
  if (_bsm.mes !== mes || _bsm.cliente !== cliente) return;   // el usuario ya cambió el filtro
  _bsm.registros = j.registros || [];
  _bsm.cierre = (j.cierres || [])[0] || null;
  _bsmRenderRegistros();
  _bsmRenderCierre();
  // Nunca registrado en la Bodega: ¿hay facturación guardada de antes?
  if (!(j.tocados || []).includes(cliente)) _bsmOfrecerImportar(mes, cliente);
}

// Meses facturados antes de la Bodega (guardados a mano en Storage SMU):
// se avisa y se ofrece pasarlos a la Bodega para poder verlos y editarlos.
async function _bsmOfrecerImportar(mes, cliente){
  let g;
  try { g = (await _bsmApi(`guardado?cliente_id=${encodeURIComponent(cliente)}&mes=${mes}`)).guardado; }
  catch (_) { return; }
  if (!g || _bsm.mes !== mes || _bsm.cliente !== cliente) return;
  const cfg = _bsmCfg();
  const partes = [];
  if (g.n_detalle) partes.push(`${g.n_detalle} alistamientos con detalle`);
  _bsmPosiciones(cfg).forEach(p => {
    if (Number(g[p.key])) partes.push(`${p.tipo === 'monto' ? _smuCop(g[p.key]) : _smuNum(g[p.key])} ${p.nombre.toLowerCase()}`);
  });
  const aviso = document.createElement('div');
  aviso.className = 'smu-aviso bsm-importar';
  aviso.innerHTML = `📄 <b>${_smuEtiquetaMes(mes)} de ${_smuEsc(cfg.nombre)} se facturó antes de la Bodega</b>
      (guardado por ${_smuEsc(g.usuario || '—')} el ${_smuEsc(g.guardado_txt)}): ${_smuEsc(partes.join(', ') || 'sin posiciones')} · total ${_smuCop(g.total)}.
      Para verlo y editarlo aquí, impórtalo; Storage SMU seguirá dando el mismo valor.
      <div style="margin-top:8px"><button class="search-btn smu-btn-guardar" id="bsm-btn-importar" onclick="bsmImportar()">⬇️ Importar a la Bodega</button></div>`;
  document.getElementById('bsm-registros').prepend(aviso);
}

async function bsmImportar(){
  const cfg = _bsmCfg();
  if (!cfg || !confirm(`¿Importar ${_smuEtiquetaMes(_bsm.mes)} de ${cfg.nombre} a la Bodega? Se crean sus registros y desde ahí se podrán editar.`)) return;
  const btn = document.getElementById('bsm-btn-importar');
  if (btn){ btn.disabled = true; btn.textContent = 'Importando…'; }
  try {
    await _bsmApi('importar', { method: 'POST', body: JSON.stringify({ cliente_id: _bsm.cliente, mes: _bsm.mes }) });
    _bsmCargar();
  } catch (e) {
    alert('No se pudo importar: ' + e.message);
    if (btn){ btn.disabled = false; btn.textContent = '⬇️ Importar a la Bodega'; }
  }
}

// ── Formulario de registro ──────────────────────────────────────────────
function bsmTipo(tipo){
  if (_bsm.editId) return;   // no se cambia el tipo de un registro en edición
  _bsm.tipo = tipo;
  _bsmRenderForm();
}

function _bsmRenderForm(reg = null){
  const cfg = _bsmCfg();
  const cont = document.getElementById('bsm-form');
  if (!cfg){ cont.innerHTML = '<div class="smu-nota">Selecciona un cliente.</div>'; return; }
  const detalle = _bsmUsaDetalle(cfg);
  if (!detalle) _bsm.tipo = 'posiciones';
  let min = `${_bsm.mes}-01`, max = _bsmUltimoDia(_bsm.mes);
  if (reg && reg.fecha < min) min = reg.fecha;   // alistamiento importado recibido el mes anterior
  const hoy = _bsmIsoHoy();
  const fechaDef = reg ? reg.fecha : (hoy >= min && hoy <= max ? hoy : min);
  const val = k => reg && reg[k] !== null && reg[k] !== undefined ? reg[k] : '';

  const tipos = detalle ? `<div class="bsm-tipos" role="tablist">
      <button type="button" role="tab" aria-selected="${_bsm.tipo === 'posiciones'}" onclick="bsmTipo('posiciones')" ${_bsm.editId ? 'disabled' : ''}>Posiciones del día</button>
      <button type="button" role="tab" aria-selected="${_bsm.tipo === 'alistamiento'}" onclick="bsmTipo('alistamiento')" ${_bsm.editId ? 'disabled' : ''}>Alistamiento con detalle</button>
    </div>` : '';

  let campos;
  if (_bsm.tipo === 'alistamiento'){
    const tiposAl = Object.keys(cfg.detalle.tarifasTipo);
    campos = `<div class="smu-grid-pos">
        <label class="smu-campo"><span>Fecha recibido</span>
          <input type="date" id="bsm-fecha" min="${min}" max="${max}" value="${_smuEsc(fechaDef)}" oninput="bsmDias()"></label>
        <label class="smu-campo"><span>Fecha salida <em>(cuando salga)</em></span>
          <input type="date" id="bsm-salida" min="${min}" value="${_smuEsc(val('fecha_salida'))}" oninput="bsmDias()"></label>
        <label class="smu-campo"><span>Días <em>(automático)</em></span>
          <input type="text" id="bsm-dias" readonly class="smu-auto"></label>
        <label class="smu-campo"><span>Piloto</span>
          <input type="text" id="bsm-piloto" maxlength="120" placeholder="Nombre del piloto" value="${_smuEsc(val('piloto'))}"></label>
        <label class="smu-campo"><span>Tipo</span>
          <select id="bsm-tipo-al"><option value=""></option>
            ${tiposAl.map(t => `<option ${val('tipo_alistamiento') === t ? 'selected' : ''}>${_smuEsc(t)}</option>`).join('')}
          </select></label>
        <label class="smu-campo"><span>Cantidad / descripción</span>
          <input type="text" id="bsm-desc" maxlength="200" placeholder="Ej. 1 fedex pak" value="${_smuEsc(val('descripcion'))}"></label>
      </div>`;
  } else {
    const hint = { entero: 'Número entero', decimal: 'Decimal, ej. 1,5 o 1/2', monto: 'Valor en COP', numero: 'Número' };
    const celdas = _bsmPosiciones(cfg).map(p => {
      const suma = SMU_SUMAN.includes(p.key);
      let v = val(p.key);
      if (v !== '') v = p.tipo === 'monto' ? Math.round(v).toLocaleString('es-CO') : String(v).replace('.', ',');
      return `<label class="smu-campo"><span>${p.nombre} <em>${suma ? '(del día)' : '(ocupación actual)'}</em></span>
          <input type="text" id="bsm-pos-${p.key}" inputmode="${p.tipo === 'entero' ? 'numeric' : 'decimal'}"
            value="${_smuEsc(v)}" placeholder="${suma ? '' : 'Sin cambio'}" title="${hint[p.tipo]}"></label>`;
    }).join('');
    campos = `<div class="smu-grid-pos">
        <label class="smu-campo"><span>Fecha</span>
          <input type="date" id="bsm-fecha" min="${min}" max="${max}" value="${_smuEsc(fechaDef)}"></label>
        ${celdas}
      </div>
      <label class="smu-campo" style="margin-top:8px"><span>Nota <em>(opcional)</em></span>
        <input type="text" id="bsm-nota" maxlength="300" value="${_smuEsc(val('nota'))}"></label>
      <div class="smu-nota" style="margin-top:6px">Lo que se deja vacío no se registra ese día. Estivas, estantes y M2: escribe la ocupación cuando cambie; Storage SMU toma el último valor del mes.</div>`;
  }

  cont.innerHTML = `${tipos}${campos}
    <div class="smu-fila-ctrl" style="justify-content:flex-end;margin-top:10px">
      <span id="bsm-form-estado" class="smu-nota" style="margin:0"></span>
      ${_bsm.editId ? '<button class="search-btn" onclick="bsmCancelarEdicion()">Cancelar</button>' : ''}
      <button class="search-btn smu-btn-guardar" id="bsm-btn-guardar" onclick="bsmGuardar()">${_bsm.editId ? '💾 Actualizar registro' : '➕ Agregar registro'}</button>
    </div>`;
  if (_bsm.tipo === 'alistamiento') bsmDias();
}

// Días = salida − recibido + 1 (como el Excel). Solo se muestra: el servidor
// lo vuelve a calcular al guardar.
function bsmDias(){
  const r = document.getElementById('bsm-fecha')?.value, s = document.getElementById('bsm-salida')?.value;
  const out = document.getElementById('bsm-dias');
  if (!out) return;
  if (!r || !s){ out.value = ''; return; }
  const dias = Math.round((new Date(s + 'T00:00') - new Date(r + 'T00:00')) / 86400000) + 1;
  out.value = dias >= 1 ? String(dias) : 'Salida antes de recibido';
}

function bsmCancelarEdicion(){
  _bsm.editId = null;
  _bsmRenderForm();
}

function bsmEditar(id){
  const reg = _bsm.registros.find(r => r.id === id);
  if (!reg) return;
  _bsm.editId = id;
  _bsm.tipo = reg.tipo;
  _bsmRenderForm(reg);
  _bsmEstado('bsm-form-estado', `Editando registro del ${_smuDmy(reg.fecha)}.`);
  document.getElementById('bsm-form')?.scrollIntoView({ behavior: 'smooth', block: 'center' });
}

async function bsmGuardar(){
  const cfg = _bsmCfg();
  if (!cfg){ alert('Selecciona un cliente.'); return; }
  const fecha = document.getElementById('bsm-fecha').value;
  const original = _bsm.editId && (_bsm.registros.find(r => r.id === _bsm.editId) || {}).fecha;
  if (!fecha || (fecha.slice(0, 7) !== _bsm.mes && fecha !== original)){
    alert(`La fecha debe estar dentro de ${_smuEtiquetaMes(_bsm.mes)} (el mes del filtro).`); return;
  }
  const body = { id: _bsm.editId || '', cliente_id: _bsm.cliente, tipo: _bsm.tipo, fecha };

  if (_bsm.tipo === 'alistamiento'){
    const salida = document.getElementById('bsm-salida').value;
    if (salida && salida < fecha){ alert('La fecha de salida no puede ser anterior a la de recibido.'); return; }
    Object.assign(body, {
      fecha_salida: salida,
      piloto: document.getElementById('bsm-piloto').value.trim(),
      tipo_alistamiento: document.getElementById('bsm-tipo-al').value,
      descripcion: document.getElementById('bsm-desc').value.trim(),
    });
  } else {
    const posiciones = {};
    let malas = [];
    _bsmPosiciones(cfg).forEach(p => {
      const el = document.getElementById('bsm-pos-' + p.key);
      const txt = el.value.trim();
      if (txt === ''){ el.classList.remove('smu-invalido'); return; }
      const r = _smuParse(txt, p.tipo);
      el.classList.toggle('smu-invalido', !r.ok);
      if (!r.ok) malas.push(p.nombre); else posiciones[p.key] = r.v;
    });
    if (malas.length){ alert('Valores inválidos en: ' + malas.join(', ') + '.'); return; }
    if (!Object.keys(posiciones).length){ alert('Registra al menos una posición.'); return; }
    Object.assign(body, { posiciones, nota: document.getElementById('bsm-nota').value.trim() });
  }

  const btn = document.getElementById('bsm-btn-guardar');
  if (btn) btn.disabled = true;
  _bsmEstado('bsm-form-estado', 'Guardando…');
  try {
    const editando = !!_bsm.editId;
    await _bsmApi('guardar', { method: 'POST', body: JSON.stringify(body) });
    _bsm.editId = null;
    _bsmRenderForm();
    _bsmEstado('bsm-form-estado', editando ? '✅ Registro actualizado.' : '✅ Registro agregado.', 'smu-ok');
    _bsmCargar();
  } catch (e) {
    _bsmEstado('bsm-form-estado', '❌ No se pudo guardar: ' + e.message, 'smu-rev');
    if (btn) btn.disabled = false;
  }
}

async function bsmEliminar(id){
  const reg = _bsm.registros.find(r => r.id === id);
  if (!reg) return;
  const que = reg.tipo === 'alistamiento' ? `el alistamiento de ${reg.piloto || 'sin piloto'} (${_smuDmy(reg.fecha)})` : `el registro del ${_smuDmy(reg.fecha)}`;
  if (!confirm(`¿Eliminar ${que}? Storage SMU dejará de contarlo.`)) return;
  try {
    await _bsmApi('eliminar', { method: 'POST', body: JSON.stringify({ id }) });
    if (_bsm.editId === id) bsmCancelarEdicion();
    _bsmCargar();
  } catch (e) {
    alert('No se pudo eliminar: ' + e.message);
  }
}

// ── Registros del mes + acumulado que verá Storage SMU ──────────────────
function _bsmRenderRegistros(){
  const cfg = _bsmCfg();
  const cont = document.getElementById('bsm-registros');
  if (!cfg){ cont.innerHTML = ''; return; }
  const etiqueta = _smuEtiquetaMes(_bsm.mes);
  const lbl = document.getElementById('bsm-registros-mes');
  if (lbl) lbl.textContent = `· ${cfg.nombre} · ${etiqueta}`;

  const acciones = r => `<td class="bsm-acciones">
      <button class="search-btn" title="Editar" onclick="bsmEditar('${_smuEsc(r.id)}')">✏️</button>
      <button class="search-btn" title="Eliminar" onclick="bsmEliminar('${_smuEsc(r.id)}')">🗑️</button></td>`;
  const quien = r => `<td class="smu-det">${_smuEsc(r.usuario)}<br>${_smuEsc(r.actualizado_txt)}</td>`;

  // Acumulado: lo mismo que Storage SMU tomará como posiciones del mes.
  const agg = _smuAgregar(cfg, _bsm.registros);
  const chips = _bsmPosiciones(cfg).map(p =>
    `<span class="bsm-chip"><b>${p.tipo === 'monto' ? _smuCop(agg.pos[p.key]) : _smuNum(agg.pos[p.key])}</b> ${p.nombre}</span>`).join('');
  const chipDetalle = _bsmUsaDetalle(cfg)
    ? `<span class="bsm-chip"><b>${agg.filas.length}</b> alistamientos con detalle${agg.filas.some(f => !f.salida) ? ` (${agg.filas.filter(f => !f.salida).length} sin salida)` : ''}</span>` : '';
  let html = `<div class="smu-seccion"><div class="smu-titulo">ACUMULADO DEL MES <span class="smu-nota">(lo que verá Storage SMU)</span></div>
    <div class="bsm-chips">${chips}${chipDetalle}</div></div>`;

  const P = _bsmPosiciones(cfg);
  const pos = _bsm.registros.filter(r => r.tipo === 'posiciones');
  html += `<div class="smu-seccion"><div class="smu-titulo">POSICIONES REGISTRADAS (${pos.length})</div>`;
  html += pos.length ? `<div class="smu-tabla-wrap"><table class="smu-tabla">
      <thead><tr><th>Fecha</th>${P.map(p => `<th class="smu-num">${p.nombre}</th>`).join('')}<th>Nota</th><th>Registrado</th><th></th></tr></thead>
      <tbody>${pos.map(r => `<tr><td>${_smuDmy(r.fecha)}</td>
        ${P.map(p => `<td class="smu-num">${r[p.key] === null || r[p.key] === undefined ? '—' : (p.tipo === 'monto' ? _smuCop(r[p.key]) : _smuNum(r[p.key]))}</td>`).join('')}
        <td class="smu-det">${_smuEsc(r.nota)}</td>${quien(r)}${acciones(r)}</tr>`).join('')}</tbody>
    </table></div>` : `<div class="smu-nota">Sin posiciones registradas en ${etiqueta}.</div>`;
  html += '</div>';

  if (_bsmUsaDetalle(cfg)){
    const al = _bsm.registros.filter(r => r.tipo === 'alistamiento');
    html += `<div class="smu-seccion"><div class="smu-titulo">ALISTAMIENTOS CON DETALLE (${al.length})</div>`;
    html += al.length ? `<div class="smu-tabla-wrap"><table class="smu-tabla">
        <thead><tr><th>#</th><th>Fecha recibido</th><th>Fecha salida</th><th class="smu-num">Días</th><th>Piloto</th><th>Tipo</th><th>Cantidad / descripción</th><th>Registrado</th><th></th></tr></thead>
        <tbody>${al.map((r, i) => `<tr><td>${i + 1}</td><td>${_smuDmy(r.fecha)}</td>
          <td>${r.fecha_salida ? _smuDmy(r.fecha_salida) : '<span class="smu-pend">Pendiente</span>'}</td>
          <td class="smu-num">${r.dias ?? '—'}</td><td>${_smuEsc(r.piloto)}</td><td>${_smuEsc(r.tipo_alistamiento)}</td>
          <td>${_smuEsc(r.descripcion)}</td>${quien(r)}${acciones(r)}</tr>`).join('')}</tbody>
      </table></div>` : `<div class="smu-nota">Sin alistamientos registrados en ${etiqueta}.</div>`;
    html += '</div>';
  }
  cont.innerHTML = html;
}

// ── Cierre del mes: IVA y observación ───────────────────────────────────
function _bsmRenderCierre(){
  const cfg = _bsmCfg();
  const cont = document.getElementById('bsm-cierre');
  if (!cfg){ cont.innerHTML = ''; return; }
  const c = _bsm.cierre;
  const iva = (c && c.iva_tratamiento) || cfg.iva || '';
  const vacia = cfg.observacion.modo === 'auto' ? 'la observación automática de Storage SMU' : `“${cfg.observacion.inicial}”`;
  cont.innerHTML = `<div class="smu-fila-ctrl">
      <label>Tratamiento IVA (${SMU_CONFIG.ivaPorcentaje}%):</label>
      <select id="bsm-iva">
        <option value="" ${!iva ? 'selected' : ''}>Seleccionar…</option>
        <option value="incluido" ${iva === 'incluido' ? 'selected' : ''}>IVA incluido</option>
        <option value="adicional" ${iva === 'adicional' ? 'selected' : ''}>IVA adicional</option>
      </select>
    </div>
    <label class="smu-campo"><span>Observación <em>(opcional — vacía = ${_smuEsc(vacia)})</em></span>
      <textarea id="bsm-obs" rows="2" maxlength="2000">${_smuEsc(c ? c.observacion : '')}</textarea></label>
    <div class="smu-fila-ctrl" style="justify-content:flex-end;margin-top:8px">
      <span id="bsm-cierre-estado" class="smu-nota" style="margin:0">${c ? `Guardado por ${_smuEsc(c.usuario || '—')} el ${_smuEsc(c.actualizado_txt)}.` : 'Sin cierre guardado: Storage SMU usa el IVA configurado del cliente.'}</span>
      <button class="search-btn smu-btn-guardar" id="bsm-btn-cierre" onclick="bsmGuardarCierre()">💾 Guardar cierre</button>
    </div>`;
}

async function bsmGuardarCierre(){
  if (!_bsmCfg()) return;
  const btn = document.getElementById('bsm-btn-cierre');
  if (btn) btn.disabled = true;
  _bsmEstado('bsm-cierre-estado', 'Guardando…');
  try {
    await _bsmApi('cierre', { method: 'POST', body: JSON.stringify({
      cliente_id: _bsm.cliente, mes: _bsm.mes,
      iva_tratamiento: document.getElementById('bsm-iva').value,
      observacion: document.getElementById('bsm-obs').value.trim(),
    }) });
    _bsmCargar();
  } catch (e) {
    _bsmEstado('bsm-cierre-estado', '❌ No se pudo guardar: ' + e.message, 'smu-rev');
    if (btn) btn.disabled = false;
  }
}

// ══ Clientes nuevos (➕ Agregar cliente / ✏️ Editar cliente) ═════════════
async function _bsmCargarClientes(){
  try { _bsmExtra = (await _bsmApi('clientes')).clientes || []; }
  catch (e) { _bsmExtra = []; alert('No se pudieron cargar los clientes creados en la Bodega: ' + e.message); }
}

// Formas de cobro por posición:
//   alistamientos → por rangos del mes (o detalle de alistamientos, abajo)
//   estibas / estantes → por negociación (1 estiba, 1/2 estante…)
//   extras → valor registrado en COP (o el Cross del detalle)
const BSM_REGLAS = {
  '':           'Sin cobro',
  negociacion:  'Por negociación',
  tramos:       'Por rangos (cantidad del mes)',
  monto:        'Valor registrado en COP',
};
const BSM_REGLAS_POS = {
  alistamientos: ['', 'tramos'],
  estivas:       ['', 'negociacion'],
  estantes:      ['', 'negociacion'],
  extras:        ['', 'monto'],
  m2:            ['', 'negociacion', 'tramos'],
  impresiones:   ['', 'negociacion', 'tramos'],
};
// Cantidades que se pueden negociar (se eligen, no se escriben).
const BSM_CANTIDADES = [
  [0.25, '1/4'], [0.5, '1/2'], [0.75, '3/4'], [1, '1'], [1.5, '1 1/2'],
  [2, '2'], [3, '3'], [4, '4'], [5, '5'], [10, '10'],
];
const BSM_TIPOS_ALIST = ['Simple', 'Especial'];
const _bsmUnidad = (p, cant) => {
  const sing = { estivas: 'Estiba', estantes: 'Estante', m2: 'M2', impresiones: 'Impresión' }[p.key] || p.nombre;
  const plur = { estivas: 'Estibas', estantes: 'Estantes', m2: 'M2', impresiones: 'Impresiones' }[p.key] || p.nombre;
  return cant > 1 ? plur : sing;
};

function bsmNuevoCliente(){ _bsmFormCliente(null); }

function bsmEditarCliente(){
  const cfg = _bsmCfg();
  if (cfg && cfg.personalizado) _bsmFormCliente(cfg.version);
}

function bsmCerrarCliente(){
  const panel = document.getElementById('bsm-cliente-panel');
  panel.style.display = 'none';
  panel.innerHTML = '';
}

// v = versión vigente del cliente (editar) o null (nuevo, todo en blanco).
function _bsmFormCliente(v){
  const panel = document.getElementById('bsm-cliente-panel');
  const nuevo = !v;
  // Un cliente nuevo arranca con la estructura usual, en blanco.
  const def = { alistamientos: { regla: 'tramos' }, estivas: { regla: 'negociacion' }, estantes: { regla: 'negociacion' }, extras: { regla: 'monto' } };
  const concepto = key => nuevo ? (def[key] || {}) : ((v.conceptos || []).find(c => c.pos === key) || {});
  const ivaSel = nuevo ? '' : (v.iva_tratamiento || '');
  const val = k => nuevo ? '' : _smuEsc(v[k] || '');
  const alist = concepto('alistamientos');
  const conDetalle = alist.regla === 'detalle_alistamientos';

  const bloques = SMU_CONFIG.posiciones.map(p => {
    let c = concepto(p.key);
    if (p.key === 'extras' && c.regla === 'detalle_cross') c = { regla: 'monto' };   // el Cross va en el detalle
    if (p.key === 'alistamientos' && conDetalle) c = { regla: 'tramos' };
    const reglas = BSM_REGLAS_POS[p.key];
    if (c.regla && !reglas.includes(c.regla)) c = {};   // forma de cobro que ya no aplica a esta posición
    const opciones = reglas.map(r => `<option value="${r}" ${(c.regla || '') === r ? 'selected' : ''}>${BSM_REGLAS[r]}</option>`).join('');
    const detalle = p.key === 'alistamientos' ? _bsmHtmlDetalleAlist(conDetalle ? alist : {}, conDetalle) : '';
    return `<div class="bsm-pos-tarifa" data-pos="${p.key}">
        <div class="smu-fila-ctrl" style="margin-bottom:6px">
          <b style="min-width:110px">${p.nombre}</b>
          <select class="bsmc-regla" onchange="bsmCambiarRegla('${p.key}')" ${p.key === 'alistamientos' && conDetalle ? 'disabled' : ''}>${opciones}</select>
        </div>
        <div class="bsmc-cuerpo" ${p.key === 'alistamientos' && conDetalle ? 'style="display:none"' : ''}>${_bsmHtmlRegla(p, c)}</div>${detalle}
      </div>`;
  }).join('');

  panel.innerHTML = `
    <div class="smu-fila-ctrl" style="justify-content:space-between">
      <div class="smu-titulo" style="margin:0">${nuevo ? 'NUEVO CLIENTE' : `EDITAR CLIENTE · ${_smuEsc(v.nombre)}`}</div>
      <button class="search-btn" onclick="bsmCerrarCliente()">✕ Cerrar</button>
    </div>
    <div class="smu-seccion"><div class="smu-titulo">INFORMACIÓN GENERAL</div>
      <div class="smu-grid-pos">
        <label class="smu-campo"><span>Cliente</span><input type="text" id="bsmc-nombre" maxlength="80" value="${val('nombre')}" placeholder="Nombre del cliente"></label>
        <label class="smu-campo"><span>KAM</span><input type="text" id="bsmc-kam" maxlength="80" value="${val('kam')}" placeholder="KAM"></label>
        <label class="smu-campo"><span>Ciudad</span><input type="text" id="bsmc-ciudad" maxlength="80" value="${val('ciudad')}" placeholder="Ciudad"></label>
        <label class="smu-campo"><span>Tratamiento IVA (${SMU_CONFIG.ivaPorcentaje}%)</span>
          <select id="bsmc-iva">
            <option value="" ${!ivaSel ? 'selected' : ''}>Seleccionar…</option>
            <option value="incluido" ${ivaSel === 'incluido' ? 'selected' : ''}>IVA incluido</option>
            <option value="adicional" ${ivaSel === 'adicional' ? 'selected' : ''}>IVA adicional</option>
          </select></label>
        <label class="smu-campo"><span>Tarifas vigentes desde</span><input type="month" id="bsmc-desde" value="${_bsm.mes}"></label>
      </div>
      ${nuevo ? '' : `<div class="smu-nota" style="margin-top:6px">Tarifas actuales vigentes desde ${_smuEtiquetaMes(v.desde_mes)}. Si guardas con ese mismo mes, se reemplazan; con otro mes, las nuevas rigen desde ese mes y los meses anteriores conservan las de antes.</div>`}
    </div>
    <div class="smu-seccion"><div class="smu-titulo">TARIFAS <span class="smu-nota">(llena solo lo que el cliente reporta; lo demás déjalo en "Sin cobro")</span></div>${bloques}</div>
    <div class="smu-fila-ctrl" style="justify-content:flex-end">
      <span id="bsmc-estado" class="smu-nota" style="margin:0"></span>
      ${nuevo ? '' : `<button class="search-btn" onclick="bsmEliminarCliente()" title="Deja de aparecer desde el mes del filtro">🗑️ Eliminar cliente</button>`}
      <button class="search-btn" onclick="bsmCerrarCliente()">Cancelar</button>
      <button class="search-btn smu-btn-guardar" id="bsmc-btn-guardar" onclick="bsmGuardarCliente()">💾 Guardar cliente</button>
    </div>`;
  panel.style.display = '';
  panel.dataset.clienteId = nuevo ? '' : v.cliente_id;
  SMU_CONFIG.posiciones.forEach(p => _bsmTramosDesde(p.key));
  panel.scrollIntoView({ behavior: 'smooth', block: 'start' });
  if (nuevo) document.getElementById('bsmc-nombre').focus();
}

// Opción desplegable: detalle de alistamientos como Envios Market (un registro
// por paquete con fechas, piloto y tipo). Cada tipo tiene su tarifa por
// alistamiento y, si aplica, el Cross = días en bodega × tarifa por día.
function _bsmHtmlDetalleAlist(c, activo){
  const tipos = c.tarifasTipo || {};
  const filas = BSM_TIPOS_ALIST.map(t => `<tr>
      <td>${t}</td>
      <td><input type="text" class="bsmc-tipo-tarifa" data-tipo="${t}" inputmode="numeric" placeholder="$ 0 (vacío = no aplica)" value="${_bsmMoneda(tipos[t])}"></td>
    </tr>`).join('');
  return `<label class="bsm-check"><input type="checkbox" id="bsmc-detalle" ${activo ? 'checked' : ''} onchange="bsmToggleDetalle()">
      Llevar <b>detalle de alistamientos</b> (un registro por paquete con fechas, piloto y tipo, como Envios Market)</label>
    <div id="bsmc-detalle-cuerpo" ${activo ? '' : 'style="display:none"'}>
      <table class="smu-tabla bsm-tarifas"><thead><tr><th>Tipo de alistamiento</th><th>Tarifa por alistamiento</th></tr></thead>
        <tbody>${filas}</tbody></table>
      <label class="smu-campo" style="max-width:320px"><span>Cross por día en bodega <em>(opcional — se cobra como Extras)</em></span>
        <input type="text" id="bsmc-cross" inputmode="numeric" placeholder="$ 0" value="${_bsmMoneda(c.tarifaCross)}"></label>
    </div>`;
}

function bsmToggleDetalle(){
  const on = document.getElementById('bsmc-detalle').checked;
  const b = _bsmBloque('alistamientos');
  document.getElementById('bsmc-detalle-cuerpo').style.display = on ? '' : 'none';
  b.querySelector('.bsmc-cuerpo').style.display = on ? 'none' : '';
  b.querySelector('.bsmc-regla').disabled = on;
}

// Tabla de la forma de cobro (negociación o rangos) con sus filas.
function _bsmHtmlRegla(p, c){
  const regla = c.regla || '';
  if (regla === 'negociacion'){
    const filas = (c.opciones && c.opciones.length ? c.opciones : [{}]).map(o => _bsmFilaNegociacion(p, o)).join('');
    return `<table class="smu-tabla bsm-tarifas"><thead><tr><th>Negociación</th><th>Tarifa</th><th></th></tr></thead>
      <tbody>${filas}</tbody></table>
      <button class="search-btn" onclick="bsmAgregarFila('${p.key}')">＋ Agregar negociación</button>`;
  }
  if (regla === 'tramos'){
    const filas = (c.tramos && c.tramos.length ? c.tramos : [{}]).map(t => _bsmFilaTramo(p, t)).join('');
    return `<table class="smu-tabla bsm-tarifas"><thead><tr><th>Rango (${p.nombre.toLowerCase()} / mes)</th><th>Tarifa</th><th></th></tr></thead>
      <tbody>${filas}</tbody></table>
      <button class="search-btn" onclick="bsmAgregarFila('${p.key}')">＋ Agregar rango</button>
      <div class="smu-nota" style="margin-top:4px">Escribe hasta dónde llega cada rango; el último déjalo vacío para "en adelante" (&gt; 500).</div>`;
  }
  if (regla === 'monto') return '<div class="smu-nota">Se factura el valor en COP que se registre en la Bodega.</div>';
  return '';
}

const _bsmMoneda = v => v === undefined || v === null || v === '' ? '' : Math.round(v).toLocaleString('es-CO');

// Negociación: la cantidad se elige (1/2, 1, 2…) y la unidad se muestra al lado.
function _bsmFilaNegociacion(p, o){
  const cant = o.cantidad === undefined ? 1 : +o.cantidad;
  const lista = BSM_CANTIDADES.some(([v]) => Math.abs(v - cant) < 1e-6) ? BSM_CANTIDADES : [...BSM_CANTIDADES, [cant, _smuNum(cant)]];
  const opciones = lista.map(([v, t]) => `<option value="${v}" ${Math.abs(v - cant) < 1e-6 ? 'selected' : ''}>${t}</option>`).join('');
  return `<tr>
      <td><span class="bsm-neg"><select class="bsmc-cant" onchange="this.nextElementSibling.textContent=_bsmUnidad(SMU_CONFIG.posiciones.find(x=>x.key==='${p.key}'),+this.value)">${opciones}</select>
        <span>${_bsmUnidad(p, cant)}</span></span></td>
      <td><input type="text" class="bsmc-tarifa" inputmode="numeric" placeholder="$ 0" value="${_bsmMoneda(o.tarifa)}"></td>
      <td><button class="search-btn" title="Quitar" onclick="bsmQuitarFila(this,'${p.key}')">🗑️</button></td>
    </tr>`;
}

// Rango: "desde – hasta" en la misma celda (el desde sale solo del rango
// anterior) y el valor al lado, como la tabla de precios.
function _bsmFilaTramo(p, t){
  const hasta = t.hasta === undefined || t.hasta === null ? '' : t.hasta;
  return `<tr>
      <td><span class="bsm-rango"><span class="bsmc-desde"></span>
        <input type="text" class="bsmc-hasta" inputmode="numeric" placeholder="en adelante" value="${hasta}" oninput="_bsmTramosDesde('${p.key}')"></span></td>
      <td><input type="text" class="bsmc-tarifa" inputmode="numeric" placeholder="$ 0" value="${_bsmMoneda(t.tarifa)}"></td>
      <td><button class="search-btn" title="Quitar" onclick="bsmQuitarFila(this,'${p.key}')">🗑️</button></td>
    </tr>`;
}

const _bsmBloque = key => document.querySelector(`#bsm-cliente-panel .bsm-pos-tarifa[data-pos="${key}"]`);

function bsmCambiarRegla(key){
  const b = _bsmBloque(key);
  const p = SMU_CONFIG.posiciones.find(x => x.key === key);
  b.querySelector('.bsmc-cuerpo').innerHTML = _bsmHtmlRegla(p, { regla: b.querySelector('.bsmc-regla').value });
  _bsmTramosDesde(key);
}

function bsmAgregarFila(key){
  const b = _bsmBloque(key);
  const p = SMU_CONFIG.posiciones.find(x => x.key === key);
  const regla = b.querySelector('.bsmc-regla').value;
  const tbody = b.querySelector('.bsmc-cuerpo tbody');
  if (tbody.rows.length >= 10){ alert('Máximo 10 filas.'); return; }
  tbody.insertAdjacentHTML('beforeend', regla === 'tramos' ? _bsmFilaTramo(p, {}) : _bsmFilaNegociacion(p, {}));
  _bsmTramosDesde(key);
}

function bsmQuitarFila(btn, key){
  const tbody = btn.closest('tbody');
  if (tbody.rows.length <= 1){ alert('Debe quedar al menos una fila. Si no se cobra, elige "Sin cobro".'); return; }
  btn.closest('tr').remove();
  _bsmTramosDesde(key);
}

// "Desde" de cada rango: 1, luego el "hasta" anterior + 1. Sin "hasta" = "> N".
function _bsmTramosDesde(key){
  const b = _bsmBloque(key);
  if (!b || b.querySelector('.bsmc-regla').value !== 'tramos') return;
  let desde = 1;
  [...b.querySelectorAll('.bsmc-cuerpo tbody tr')].forEach(tr => {
    const h = String(tr.querySelector('.bsmc-hasta').value).trim();
    const n = /^\d+$/.test(h) ? +h : null;
    tr.querySelector('.bsmc-desde').textContent = n === null ? `> ${desde - 1}` : `${desde} –`;
    if (n !== null) desde = n + 1;
  });
}

// Lee el formulario → payload de POST /api/bodega_smu/cliente, o String con el error.
function _bsmLeerCliente(){
  const txt = id => document.getElementById(id).value.trim();
  const body = {
    cliente_id: document.getElementById('bsm-cliente-panel').dataset.clienteId || '',
    nombre: txt('bsmc-nombre'), kam: txt('bsmc-kam'), ciudad: txt('bsmc-ciudad'),
    iva_tratamiento: document.getElementById('bsmc-iva').value, desde: txt('bsmc-desde'),
    conceptos: [],
  };
  if (!body.nombre) return 'Escribe el nombre del cliente.';
  if (!body.kam) return 'Escribe el KAM.';
  if (!body.ciudad) return 'Escribe la ciudad.';
  if (!/^\d{4}-\d{2}$/.test(body.desde)) return 'Elige desde qué mes rigen las tarifas.';

  const conDetalle = document.getElementById('bsmc-detalle').checked;
  let cross = 0;
  for (const p of SMU_CONFIG.posiciones){
    const b = _bsmBloque(p.key);
    const regla = b.querySelector('.bsmc-regla').value;
    let c = { pos: p.key };
    if (regla) c.regla = regla;
    const filas = [...b.querySelectorAll('.bsmc-cuerpo tbody tr')];

    if (p.key === 'alistamientos' && conDetalle){
      const tarifasTipo = {};
      for (const inp of b.querySelectorAll('.bsmc-tipo-tarifa')){
        if (!inp.value.trim()) continue;
        const t = _smuParse(inp.value, 'monto');
        if (!t.ok) return `Detalle de alistamientos: la tarifa ${inp.dataset.tipo} no es válida.`;
        tarifasTipo[inp.dataset.tipo] = t.v;
      }
      if (!Object.keys(tarifasTipo).length) return 'Detalle de alistamientos: escribe la tarifa de al menos un tipo (Simple o Especial).';
      const cr = _smuParse(document.getElementById('bsmc-cross').value, 'monto');
      if (!cr.ok) return 'Detalle de alistamientos: el Cross por día no es válido.';
      cross = cr.v;
      c = { pos: p.key, regla: 'detalle_alistamientos', tarifasTipo };
      if (cross > 0) c.tarifaCross = cross;
    } else if (p.key === 'extras' && cross > 0){
      c = { pos: p.key, regla: 'detalle_cross' };   // con Cross, los extras salen del detalle
    } else if (regla === 'negociacion'){
      c.opciones = [];
      for (const [i, tr] of filas.entries()){
        const cant = +tr.querySelector('.bsmc-cant').value;
        const tarTxt = tr.querySelector('.bsmc-tarifa').value.trim();
        const tar = _smuParse(tarTxt, 'monto');
        if (!tarTxt || !tar.ok) return `${p.nombre}: falta la tarifa de la negociación ${i + 1}.`;
        if (c.opciones.some(o => Math.abs(o.cantidad - cant) < 1e-6)) return `${p.nombre}: la cantidad ${_smuNum(cant)} está repetida.`;
        c.opciones.push({ cantidad: cant, tarifa: tar.v });
      }
    } else if (regla === 'tramos'){
      c.tramos = [];
      let prev = 0;
      for (const [i, tr] of filas.entries()){
        const h = tr.querySelector('.bsmc-hasta').value.trim();
        const tarTxt = tr.querySelector('.bsmc-tarifa').value.trim();
        const tar = _smuParse(tarTxt, 'monto');
        const ultimo = i === filas.length - 1;
        if (!tarTxt || !tar.ok) return `${p.nombre}: falta la tarifa del rango ${i + 1}.`;
        if (h === '' && !ultimo) return `${p.nombre}: solo el último rango puede quedar "en adelante".`;
        if (h !== '' && (!/^\d+$/.test(h) || +h <= prev)) return `${p.nombre}: el rango ${i + 1} debe terminar en un número entero mayor que el anterior.`;
        if (h !== '') prev = +h;
        c.tramos.push({ hasta: h === '' ? null : +h, tarifa: tar.v });
      }
    }
    if (p.key !== 'm2' || c.regla) body.conceptos.push(c);
  }
  return body;
}

async function bsmGuardarCliente(){
  const body = _bsmLeerCliente();
  if (typeof body === 'string'){ alert(body); return; }
  if (!body.cliente_id){
    const norm = t => t.normalize('NFD').replace(/[\u0300-\u036f]/g, '').trim().toLowerCase();
    const todos = { ...SMU_CONFIG.clientes, ..._smuClientesDelMes(_bsmExtra || [], '9999-12') };
    const igual = Object.values(todos).find(c => norm(c.nombre) === norm(body.nombre) && norm(c.ciudad) === norm(body.ciudad));
    if (igual && !confirm(`Ya existe "${igual.nombre}" en ${igual.ciudad}. ¿Crear otro cliente con el mismo nombre?`)) return;
  }
  const btn = document.getElementById('bsmc-btn-guardar');
  btn.disabled = true;
  _bsmEstado('bsmc-estado', 'Guardando…');
  try {
    const r = await _bsmApi('cliente', { method: 'POST', body: JSON.stringify(body) });
    await _bsmCargarClientes();
    bsmCerrarCliente();
    // Si las tarifas rigen desde otro mes, se lleva el filtro a ese mes.
    if (body.desde > _bsm.mes){
      document.getElementById('bsm-f-mes').value  = body.desde.slice(5, 7);
      document.getElementById('bsm-f-anio').value = body.desde.slice(0, 4);
    }
    // bsmBuscar rehace la lista de clientes del mes; se deja elegido el guardado.
    const sel = document.getElementById('bsm-f-cliente');
    _smuLlenarSelect(sel, _smuClientesDelMes(_bsmExtra, `${document.getElementById('bsm-f-anio').value}-${document.getElementById('bsm-f-mes').value}`));
    sel.value = r.cliente_id;
    bsmBuscar();
  } catch (e) {
    _bsmEstado('bsmc-estado', '❌ No se pudo guardar: ' + e.message, 'smu-rev');
    btn.disabled = false;
  }
}

async function bsmEliminarCliente(){
  const id = document.getElementById('bsm-cliente-panel').dataset.clienteId;
  const cfg = _bsmCfgs[id];
  if (!id || !cfg) return;
  if (!confirm(`¿Eliminar a ${cfg.nombre} desde ${_smuEtiquetaMes(_bsm.mes)}? Dejará de aparecer en la Bodega y en Storage SMU desde ese mes (los meses anteriores no cambian).`)) return;
  try {
    await _bsmApi('cliente_eliminar', { method: 'POST', body: JSON.stringify({ cliente_id: id, desde: _bsm.mes }) });
    await _bsmCargarClientes();
    bsmCerrarCliente();
    bsmBuscar();
  } catch (e) {
    alert('No se pudo eliminar: ' + e.message);
  }
}
