// app/assets/javascripts/saldos_picash.js
// Informes → Saldos Picash (Confirmación de Saldos Picash).
//
// Mes/Año  → cortes guardados (Api::SaldosPicashController#cortes). "Generar corte"
//            corre la query del mes en ClickHouse (job de varios minutos).
// Vista    → una hoja del Excel (USER, COMPANY, EMPLEADOS…, NICARAGUA, MEXICO) con sus
//            dos tablas dinámicas: positivos y negativos. Clic en una fila = detalle.
// Moneda   → la del filtro CURRENCY de la hoja (COP, NIO, MXN); COMPANY y DRIVERS
//            suman todas las monedas, igual que en el Excel.
// Excel    → el libro oficial completo (job) · Email → modal genérico (ENVIAR_EMAIL_CONFIGS).
//
// Usa los globales API y _sesionToken de dashboard.js. Todo con prefijo _spk/spk
// para no chocar con declaraciones de dashboard.js.

var _spk = { init: false, mes: null, vista: 'USER', resumen: null, cortes: [], trabajando: false };

var SPK_MESES = ['Enero', 'Febrero', 'Marzo', 'Abril', 'Mayo', 'Junio', 'Julio', 'Agosto', 'Septiembre',
                 'Octubre', 'Noviembre', 'Diciembre'];

function _spkMes() {
  var m = document.getElementById('spk-f-mes');
  var a = document.getElementById('spk-f-anio');
  return (m && a && a.value) ? (a.value + '-' + m.value) : (_spk.mes || '');
}

function _spkEsc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
  });
}

function _spkNombreMes(mes) {
  var p = mes.split('-');
  return SPK_MESES[Number(p[1]) - 1] + ' ' + p[0];
}

function _spkMoneda(valor, moneda) {
  var n = Number(valor || 0);
  var txt = n.toLocaleString('es-CO', { maximumFractionDigits: 0 });
  return '$ ' + txt + (moneda ? ' ' + moneda : '');
}

function _spkSetEstado(txt) {
  var el = document.getElementById('spk-estado');
  if (el) el.textContent = txt || '';
}

async function _spkApi(ruta, opts) {
  opts = opts || {};
  var headers = Object.assign({ 'X-Token': _sesionToken }, opts.body ? { 'Content-Type': 'application/json' } : {});
  var resp = await fetch(API + '/api/saldos_picash/' + ruta, Object.assign({}, opts, { headers: headers }));
  var j = await resp.json().catch(function () { return {}; });
  if (!resp.ok && resp.status !== 202) throw new Error(j.error || ('HTTP ' + resp.status));
  return j;
}

// Espera un job (corte o Excel). onTick(segundos) para mostrar el avance.
async function _spkEsperar(jobId, onTick) {
  var inicio = Date.now();
  while (Date.now() - inicio < 40 * 60 * 1000) {
    await new Promise(function (r) { setTimeout(r, 3000); });
    var j = await _spkApi('job_status/' + encodeURIComponent(jobId));
    if (j.status === 'done') return j.result || {};
    if (onTick) onTick(j.elapsed_sec || Math.round((Date.now() - inicio) / 1000));
  }
  throw new Error('El trabajo tardó demasiado; revisa de nuevo en unos minutos.');
}

async function _spkInit() {
  if (_spk.init) return;
  _spk.init = true;
  await _spkCargarCortes(null);
}

async function _spkCargarCortes(mesPreferido) {
  var selMes = document.getElementById('spk-f-mes');
  var selAnio = document.getElementById('spk-f-anio');
  try {
    var j = await _spkApi('cortes');
    _spk.cortes = j.cortes || [];
    // Años: el anterior y el actual, más cualquier año con corte guardado.
    var actual = new Date().getFullYear();
    var anios = {};
    anios[actual] = true; anios[actual - 1] = true;
    _spk.cortes.forEach(function (c) { anios[Number(c.mes.slice(0, 4))] = true; });
    var previoMes = selAnio.value ? _spkMes() : null;   // antes de rehacer las opciones
    selAnio.innerHTML = Object.keys(anios).map(Number).sort(function (x, y) { return y - x; })
      .map(function (a) { return '<option value="' + a + '">' + a + '</option>'; }).join('');
    // Mes por defecto: el pedido, el que ya estaba elegido o el del último corte (si no hay, el mes anterior).
    var elegido = mesPreferido || previoMes || (_spk.cortes[0] && _spk.cortes[0].mes);
    if (!elegido) {
      var d = new Date(); d.setDate(1); d.setMonth(d.getMonth() - 1);
      elegido = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0');
    }
    selAnio.value = elegido.slice(0, 4);
    selMes.value = elegido.slice(5, 7);
    (j.en_curso || []).forEach(function (e) { _spkSeguirCorte(e.mes, e.job_id); });
    await spkCambiarMes();
  } catch (e) {
    _spkSetEstado('');
    document.getElementById('spk-contenido').innerHTML = '<div class="spk-panel spk-vacio">No se pudieron cargar los cortes: ' + _spkEsc(e.message) + '</div>';
  }
}

async function spkCambiarMes() {
  _spk.mes = _spkMes();
  document.getElementById('spk-detalle').style.display = 'none';
  var cont = document.getElementById('spk-contenido');
  cont.innerHTML = '<div class="spk-panel spk-vacio">Cargando ' + _spkEsc(_spkNombreMes(_spk.mes)) + '…</div>';
  try {
    var j = await _spkApi('resumen?mes=' + encodeURIComponent(_spk.mes));
    if (!j.disponible) {
      _spk.resumen = null;
      document.getElementById('spk-vistas').innerHTML = '';
      document.getElementById('spk-meta').textContent = '';
      cont.innerHTML = '<div class="spk-panel spk-vacio" style="grid-column:1/-1">' + _spkEsc(_spkNombreMes(_spk.mes)) +
        ' no tiene corte guardado. Usa <b>Generar corte</b> para correr la consulta del mes (tarda unos minutos).</div>';
      return;
    }
    _spk.resumen = j;
    if (!j.vistas.some(function (v) { return v.clave === _spk.vista; })) _spk.vista = j.vistas[0].clave;
    var c = j.corte;
    document.getElementById('spk-meta').textContent = 'Corte de ' + _spkNombreMes(c.mes) + ' · generado ' + c.generado +
      (c.generado_por ? ' por ' + c.generado_por : '') + ' · ' + Number(c.filas).toLocaleString('es-CO') + ' billeteras';
    _spkPintarVistas();
    _spkPintarVista();
  } catch (e) {
    cont.innerHTML = '<div class="spk-panel spk-vacio" style="grid-column:1/-1">Error: ' + _spkEsc(e.message) + '</div>';
  }
}

function _spkPintarVistas() {
  var cont = document.getElementById('spk-vistas');
  cont.innerHTML = _spk.resumen.vistas.map(function (v) {
    var sel = v.clave === _spk.vista;
    return '<button type="button" role="tab" aria-selected="' + sel + '" data-vista="' + _spkEsc(v.clave) + '">' +
      _spkEsc(v.nombre) + '</button>';
  }).join('');
  Array.prototype.forEach.call(cont.querySelectorAll('button'), function (b) {
    b.addEventListener('click', function () { spkElegirVista(b.getAttribute('data-vista')); });
  });
}

function spkElegirVista(clave) {
  _spk.vista = clave;
  document.getElementById('spk-detalle').style.display = 'none';
  _spkPintarVistas();
  _spkPintarVista();
}

function _spkVistaActual() {
  return _spk.resumen.vistas.find(function (v) { return v.clave === _spk.vista; });
}

function _spkPintarVista() {
  var v = _spkVistaActual();
  var mon = v.moneda;
  var filtros = Object.keys(v.filtros).filter(function (k) { return v.filtros[k]; })
    .map(function (k) { return k + ': ' + v.filtros[k].join(', '); }).join(' · ');
  var tabla = function (t, titulo, signo) {
    if (!t) return '<div class="spk-panel"><h4>' + titulo + '</h4><div class="spk-vacio">Sin tabla en el Excel.</div></div>';
    var filas = t.filas.map(function (f, i) {
      var et = f.etiquetas.filter(function (x) { return x !== null; });
      return '<tr class="spk-fila" tabindex="0" data-signo="' + signo + '" data-i="' + i + '" title="Ver detalle">' +
        '<td>' + _spkEsc(et[0]) + '</td><td>' + _spkEsc(et.slice(1).join(' · ')) + '</td>' +
        '<td class="num' + (f.valor < 0 ? ' spk-neg' : '') + '">' + _spkMoneda(f.valor, mon) + '</td></tr>';
    }).join('');
    if (!t.filas.length) filas = '<tr><td colspan="3" class="spk-vacio">Sin billeteras con saldo ' + titulo.toLowerCase() + ' en esta hoja.</td></tr>';
    return '<div class="spk-panel"><h4>' + titulo + '</h4><div class="spk-sub">' + _spkEsc(t.tabla) + ' · ' +
      (mon ? 'valores en ' + mon : 'todas las monedas sumadas (como el Excel)') + '</div>' +
      '<table class="spk-tabla"><thead><tr><th scope="col">TYPE</th><th scope="col">TYPE_USER</th><th scope="col" class="num">Suma de SALDO_ACTUAL</th></tr></thead>' +
      '<tbody>' + filas + '<tr class="spk-total"><td colspan="2">Total general</td><td class="num' + (t.total < 0 ? ' spk-neg' : '') + '">' +
      _spkMoneda(t.total, mon) + '</td></tr>' + _spkFilaPrevio(t.total, previo && previo[signo === 'POSITIVO' ? 'positivos' : 'negativos'], mon) +
      '</tbody></table></div>';
  };
  var ch = _spk.resumen.chequeos || {};
  var previo = ch.previo && ch.previo[v.clave];
  var cont = document.getElementById('spk-contenido');
  cont.innerHTML = _spkAvisos(ch.avisos) +
    '<div class="spk-sub" style="grid-column:1/-1;margin:0">Filtros de la hoja: ' + _spkEsc(filtros || 'ninguno') + '</div>' +
    tabla(v.positivos, 'Positivos', 'POSITIVO') + tabla(v.negativos, 'Negativos', 'NEGATIVO');
  Array.prototype.forEach.call(cont.querySelectorAll('tr.spk-fila'), function (tr) {
    var abrir = function () { spkDetalle(tr.getAttribute('data-signo'), Number(tr.getAttribute('data-i'))); };
    tr.addEventListener('click', abrir);
    tr.addEventListener('keydown', function (ev) { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); abrir(); } });
  });
}

// Total del mes anterior (corte vigente) y variación, debajo del total general.
function _spkFilaPrevio(total, antes, mon) {
  var mesAnt = (_spk.resumen.chequeos || {}).mes_anterior;
  if (!mesAnt || antes === null || antes === undefined) return '';
  var dif = antes ? Math.round((total - antes) / Math.abs(antes) * 100) : null;
  return '<tr class="spk-previo"><td colspan="2">' + _spkEsc(_spkNombreMes(mesAnt)) + '</td><td class="num">' +
    _spkMoneda(antes, mon) + (dif === null ? '' : ' (' + (dif > 0 ? '+' : '') + dif + ' %)') + '</td></tr>';
}

// Avisos del corte (variación fuerte contra el mes anterior, una billetera que domina una tabla, USER_ID vacíos).
function _spkAvisos(avisos) {
  if (!avisos || !avisos.length) return '';
  return '<div class="spk-avisos" role="alert" style="grid-column:1/-1"><b>Revisar antes de dar el corte por bueno</b><ul>' +
    avisos.map(function (a) { return '<li>' + _spkEsc(a.texto) + '</li>'; }).join('') + '</ul></div>';
}

async function spkDetalle(signo, i) {
  var v = _spkVistaActual();
  var t = signo === 'POSITIVO' ? v.positivos : v.negativos;
  var et = t.filas[i].etiquetas.filter(function (x) { return x !== null; });
  var panel = document.getElementById('spk-detalle');
  panel.style.display = '';
  panel.innerHTML = '<div class="spk-vacio">Cargando detalle…</div>';
  var qs = 'mes=' + encodeURIComponent(_spk.mes) + '&vista=' + encodeURIComponent(v.clave) + '&signo=' + signo +
    et.map(function (e) { return '&n[]=' + encodeURIComponent(e); }).join('');
  try {
    var d = await _spkApi('detalle?' + qs);
    var filas = d.filas.map(function (f) {
      return '<tr>' + f.etiquetas.map(function (x) { return '<td>' + _spkEsc(x) + '</td>'; }).join('') +
        '<td class="num' + (f.valor < 0 ? ' spk-neg' : '') + '">' + _spkMoneda(f.valor, v.moneda) + '</td></tr>';
    }).join('');
    panel.innerHTML = '<h4>Detalle · ' + _spkEsc(v.nombre) + ' · ' + (signo === 'POSITIVO' ? 'positivos' : 'negativos') + ' · ' + _spkEsc(et.join(' · ')) + '</h4>' +
      '<div class="spk-sub">' + d.total_grupos.toLocaleString('es-CO') + ' registro(s)' +
      (d.total_grupos > d.filas.length ? ' · se muestran los ' + d.filas.length + ' de mayor valor absoluto' : '') + '</div>' +
      '<table class="spk-tabla"><thead><tr>' + d.niveles.map(function (n) { return '<th scope="col">' + _spkEsc(n) + '</th>'; }).join('') +
      '<th scope="col" class="num">Suma de SALDO_ACTUAL</th></tr></thead><tbody>' + filas + '</tbody></table>';
    panel.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  } catch (e) {
    panel.innerHTML = '<div class="spk-vacio">Error: ' + _spkEsc(e.message) + '</div>';
  }
}

async function spkGenerarCorte() {
  var mes = _spkMes();
  if (!mes) return;
  var existe = _spk.cortes.some(function (c) { return c.mes === mes; });
  var msg = existe
    ? 'Ya hay un corte de ' + _spkNombreMes(mes) + '. ¿Generar uno nuevo? Tomará los saldos de HOY y reemplazará al anterior en el portal.'
    : '¿Generar el corte de ' + _spkNombreMes(mes) + '? La consulta tarda unos minutos y toma los saldos de hoy.';
  if (!confirm(msg)) return;
  try {
    var j = await _spkApi('generar_corte', { method: 'POST', body: JSON.stringify({ mes: mes }) });
    _spkSeguirCorte(mes, j.job_id);
  } catch (e) {
    alert('No se pudo iniciar el corte: ' + e.message);
  }
}

async function _spkSeguirCorte(mes, jobId) {
  var btn = document.getElementById('spk-btn-corte');
  btn.disabled = true;
  try {
    var r = await _spkEsperar(jobId, function (s) {
      _spkSetEstado('Generando corte de ' + _spkNombreMes(mes) + '… ' + Math.floor(s / 60) + ' min ' + (s % 60) + ' s');
    });
    _spkSetEstado('Corte de ' + _spkNombreMes(mes) + ' listo: ' + Number(r.filas).toLocaleString('es-CO') + ' billeteras.');
    await _spkCargarCortes(mes);
  } catch (e) {
    _spkSetEstado('');
    alert('El corte de ' + _spkNombreMes(mes) + ' falló: ' + e.message);
  } finally {
    btn.disabled = false;
  }
}

async function spkDescargarExcel() {
  var mes = _spkMes();
  var btn = document.getElementById('spk-btn-excel');
  if (!_spk.resumen) { alert('Este mes no tiene corte guardado.'); return; }
  btn.disabled = true;
  try {
    var j = await _spkApi('excel?mes=' + encodeURIComponent(mes));
    await _spkEsperar(j.job_id, function (s) { _spkSetEstado('Armando el Excel… ' + s + ' s'); });
    _spkSetEstado('Descargando…');
    var resp = await fetch(API + '/api/saldos_picash/excel?download=1&job_id=' + encodeURIComponent(j.job_id),
                           { headers: { 'X-Token': _sesionToken } });
    if (!resp.ok) { var e = await resp.json().catch(function () { return {}; }); throw new Error(e.error || ('HTTP ' + resp.status)); }
    var cd = resp.headers.get('Content-Disposition') || '';
    var m = /filename\*=UTF-8''([^;]+)|filename="?([^";]+)"?/i.exec(cd);
    var nombre = m ? decodeURIComponent(m[1] || m[2]) : ('SALDOS ' + mes + '.xlsx');
    var url = URL.createObjectURL(await resp.blob());
    var a = Object.assign(document.createElement('a'), { href: url, download: nombre });
    document.body.appendChild(a); a.click(); a.remove(); URL.revokeObjectURL(url);
    _spkSetEstado('');
  } catch (e) {
    _spkSetEstado('');
    alert('No se pudo generar el Excel: ' + e.message);
  } finally {
    btn.disabled = false;
  }
}
