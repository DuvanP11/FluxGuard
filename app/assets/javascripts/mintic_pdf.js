// app/assets/javascripts/mintic_pdf.js
// MINTIC → "Convertir PDFs": facturas PDF de Pibox → facturas.json, en el navegador.
//
// Reemplaza al extractor que corría en la Windows (mintic_facturas/procesar_facturas_mintic.py,
// repo DuvanP11/picap-monitoreo): mismos 11 campos (dataclass FacturaExtraida), mismas
// expresiones regulares y el mismo orden por número de factura. El texto del PDF se lee con
// pdf.js (cdnjs) y se rearma por líneas como lo hace pdfplumber (misma altura = misma línea).
// Los PDFs no salen del navegador: solo el JSON final se sube con /api/mintic/upload_facturas.
//
// Usa los globales API y _sesionToken de dashboard.js y subirFacturasMintic(...) para subir.
// Prefijo de ids: mpdf-. Funciones con prefijo _mpdf / mpdf.

var MPDF_PDFJS     = 'https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.min.js';
var MPDF_PDFJS_WKR = 'https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.worker.min.js';

var MPDF_MESES = {
  enero: 1, febrero: 2, marzo: 3, abril: 4, mayo: 5, junio: 6, julio: 7, agosto: 8,
  septiembre: 9, setiembre: 9, octubre: 10, noviembre: 11, diciembre: 12,
};

// Ciudades para separar "<NOMBRE CLIENTE> <CIUDAD>" (más largas primero, como el script).
var MPDF_CIUDADES = [
  'Bogotá D.C.', 'Bogota D.C.', 'Bogotá D. C.', 'Bogota D. C.', 'Bogotá', 'Bogota', 'Medellín', 'Medellin',
  'Santa Marta', 'Santa Marta D.T.C.H.', 'Cartagena de Indias', 'Cartagena', 'Cali', 'Barranquilla', 'Cúcuta',
  'Cucuta', 'Bucaramanga', 'Pereira', 'Manizales', 'Ibagué', 'Ibague', 'Soledad', 'Soacha', 'Villavicencio',
  'Pasto', 'Montería', 'Monteria', 'Neiva', 'Armenia', 'Popayán', 'Popayan', 'Valledupar', 'Tunja', 'Sincelejo',
  'Riohacha', 'Quibdó', 'Quibdo', 'Florencia', 'Yopal', 'Leticia', 'Mocoa', 'Inírida', 'Inirida', 'Arauca',
  'Bello', 'Itagüí', 'Itagui', 'Envigado', 'Sabaneta', 'Rionegro', 'Chía', 'Chia', 'Mosquera', 'Funza',
  'Facatativá', 'Facatativa', 'Zipaquirá', 'Zipaquira', 'Tocancipá', 'Tocancipa', 'Madrid', 'Palmira', 'Buga',
  'Buenaventura', 'Tuluá', 'Tulua', 'Floridablanca', 'Girón', 'Giron', 'Piedecuesta', 'Apartadó', 'Apartado',
  'Turbaco', 'Magangué', 'Magangue', 'Sogamoso', 'Duitama', 'Chiquinquirá', 'Chiquinquira', 'Maicao', 'Fonseca',
].map(function (c, i) { return [c, i]; })
  .sort(function (a, b) { return b[0].length - a[0].length || a[1] - b[1]; })   // estable, como sorted(key=len)
  .map(function (x) { return x[0]; });

function _mpdfNormMes(s) {
  return String(s || '').normalize('NFKD').replace(/[̀-ͯ]/g, '').toLowerCase().trim();
}

function _mpdf2(n) { return String(n).padStart(2, '0'); }

// ── Texto del PDF por líneas (equivalente a pdfplumber.extract_text) ─────────────────────
// Agrupa los fragmentos por su línea base (tolerancia de 3 pt), los ordena de izquierda a
// derecha y mete un espacio cuando hay separación entre fragmentos.
function mpdfLineasDePagina(items) {
  var frag = items.filter(function (it) { return it.str !== undefined && it.str !== ''; }).map(function (it) {
    return { s: it.str, x: it.transform[4], y: it.transform[5], w: it.width || 0, h: Math.abs(it.transform[3]) || it.height || 0 };
  });
  frag.sort(function (a, b) { return b.y - a.y || a.x - b.x; });
  var lineas = [];
  frag.forEach(function (f) {
    var l = lineas.length ? lineas[lineas.length - 1] : null;
    if (l && Math.abs(l.y - f.y) <= 3) l.frag.push(f);
    else lineas.push({ y: f.y, frag: [f] });
  });
  return lineas.map(function (l) {
    l.frag.sort(function (a, b) { return a.x - b.x; });
    var txt = '';
    var fin = null;
    l.frag.forEach(function (f) {
      if (fin !== null) {
        var gap = f.x - fin;
        var tam = f.h || 8;
        if (gap > tam * 0.15 && !/\s$/.test(txt) && !/^\s/.test(f.s)) txt += ' ';
      }
      txt += f.s;
      fin = f.x + f.w;
    });
    return txt.replace(/\s+/g, ' ').trim();
  }).filter(function (t) { return t !== ''; });
}

async function mpdfTextoDePdf(pdfjsLib, bytes) {
  var doc = await pdfjsLib.getDocument({ data: bytes, isEvalSupported: false }).promise;
  var lineas = [];
  for (var n = 1; n <= doc.numPages; n++) {
    var pag = await doc.getPage(n);
    var tc = await pag.getTextContent();
    lineas = lineas.concat(mpdfLineasDePagina(tc.items));
  }
  await doc.destroy();
  return lineas.join('\n');
}

// ── Los 11 campos (mismas reglas que extraer_campos del script de Windows) ────────────────
function mpdfExtraerCampos(texto, archivo) {
  var m = /EXP-?(\d+)/i.exec(archivo);
  var numFactura = m ? 'EXP' + parseInt(m[1], 10) : ((m = /\bEXP\s*0*(\d+)\b/i.exec(texto)) ? 'EXP' + parseInt(m[1], 10) : '');

  var fechasHora = [];
  var re = /(\d{2}\/\d{2}\/\d{4})\s+\d{2}:\d{2}:\d{2}\s*(?:a|p)\.?\s*m\.?/gi;
  while ((m = re.exec(texto)) !== null) fechasHora.push(m[1]);
  var fechaEmis = fechasHora[0] || '';
  var fechaVenc = fechasHora[1] || '';

  var nit = '', cliente = '', ciudad = '';
  m = /NIT\s*\/\s*C[ÉE]DULA\s+CLIENTE\s+CIUDAD[\r\n]+([^\r\n]+)/i.exec(texto);
  if (m) {
    var linea = m[1].trim();
    var cliCdd = '';
    var m2 = /^(\d+)\s+(\d)\s+(.+)$/.exec(linea);
    if (m2) { nit = m2[1]; cliCdd = m2[3].trim(); }
    else if ((m2 = /^(\d+)\s+(.+)$/.exec(linea))) { nit = m2[1]; cliCdd = m2[2].trim(); }
    if (cliCdd) {
      for (var i = 0; i < MPDF_CIUDADES.length; i++) {
        var c = MPDF_CIUDADES[i];
        if (cliCdd.toLowerCase().endsWith(c.toLowerCase())) {
          cliente = cliCdd.slice(0, cliCdd.length - c.length).trim();
          ciudad = c;
          break;
        }
      }
      if (!cliente) {
        var k = cliCdd.lastIndexOf(' ');
        if (k > 0) { cliente = cliCdd.slice(0, k).trim(); ciudad = cliCdd.slice(k + 1).trim(); }
        else cliente = cliCdd;
      }
    }
  }

  var total = 0;
  m = /TOTAL\s+A\s+PAGAR\s+([\d.,]+)/i.exec(texto);
  if (m) {
    var v = parseFloat(m[1].replace(/\./g, '').replace(',', '.'));
    total = isFinite(v) ? Math.trunc(v) : 0;
  }

  var ini = '', fin = '';
  m = /desde\s+el\s+(\d{2}\/\d{2}\/\d{4})\s+hasta\s+el\s+(\d{2}\/\d{2}\/\d{4})/i.exec(texto);
  if (m) { ini = m[1]; fin = m[2]; }
  if (!ini) {
    m = /DEL\s+(\d{1,2})\s+AL\s+(\d{1,2})\s+de\s+([A-Za-zÁÉÍÓÚáéíóúÑñÜü]+)\s+del\s+a[ñn]o\s+(\d{4})/i.exec(texto);
    if (m) {
      var mes = MPDF_MESES[_mpdfNormMes(m[3])];
      if (mes) { ini = _mpdf2(+m[1]) + '/' + _mpdf2(mes) + '/' + m[4]; fin = _mpdf2(+m[2]) + '/' + _mpdf2(mes) + '/' + m[4]; }
    }
  }
  if (!ini) {
    m = /mes\s+de\s+([A-Za-zÁÉÍÓÚáéíóúÑñÜü]+)\s+del\s+a[ñn]o\s+(\d{4})/i.exec(texto);
    if (m) {
      var mes2 = MPDF_MESES[_mpdfNormMes(m[1])];
      if (mes2) {
        var anio = +m[2];
        var ultimo = new Date(anio, mes2, 0).getDate();
        ini = '01/' + _mpdf2(mes2) + '/' + anio;
        fin = _mpdf2(ultimo) + '/' + _mpdf2(mes2) + '/' + anio;
      }
    }
  }

  return {
    Archivo: archivo,
    Numero_Factura: numFactura,
    NIT_Cliente: nit,
    Cliente: cliente,
    Ciudad: ciudad,
    Fecha_Emision: fechaEmis,
    Fecha_Vencimiento: fechaVenc,
    Total_Pagar: total,
    Fecha_Inicio_Periodo: ini,
    Fecha_Fin_Periodo: fin,
    Periodo_Completo: ini && fin ? ini + ' hasta el ' + fin : '',
  };
}

// Orden del script: por número de factura ascendente (dígitos del Numero_Factura).
function mpdfOrdenar(facturas) {
  return facturas.map(function (f, i) { return [f, i]; }).sort(function (a, b) {
    var na = parseInt(String(a[0].Numero_Factura).replace(/\D/g, '') || '0', 10);
    var nb = parseInt(String(b[0].Numero_Factura).replace(/\D/g, '') || '0', 10);
    return na - nb || a[1] - b[1];
  }).map(function (x) { return x[0]; });
}

// ── Ventana emergente ─────────────────────────────────────────────────────────────────────
var _mpdf = { archivos: [], facturas: null, errores: [], pdfjs: null };

function _mpdfEsc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
    return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
  });
}

function _mpdfCargarPdfjs() {
  if (_mpdf.pdfjs) return Promise.resolve(_mpdf.pdfjs);
  if (window.pdfjsLib) { window.pdfjsLib.GlobalWorkerOptions.workerSrc = MPDF_PDFJS_WKR; _mpdf.pdfjs = window.pdfjsLib; return Promise.resolve(_mpdf.pdfjs); }
  return new Promise(function (ok, mal) {
    var s = document.createElement('script');
    s.src = MPDF_PDFJS;
    s.onload = function () {
      window.pdfjsLib.GlobalWorkerOptions.workerSrc = MPDF_PDFJS_WKR;
      _mpdf.pdfjs = window.pdfjsLib;
      ok(_mpdf.pdfjs);
    };
    s.onerror = function () { mal(new Error('No se pudo cargar el lector de PDF (pdf.js).')); };
    document.head.appendChild(s);
  });
}

function mpdfAbrir() {
  _mpdf.archivos = []; _mpdf.facturas = null; _mpdf.errores = [];
  document.getElementById('mpdf-input').value = '';
  document.getElementById('mpdf-modal').style.display = 'flex';
  _mpdfPintar();
  _mpdfCargarPdfjs().catch(function () {});   // precarga
}

function mpdfCerrar() {
  document.getElementById('mpdf-modal').style.display = 'none';
}

function mpdfAgregar(input) {
  var nuevos = Array.prototype.filter.call(input.files || [], function (f) {
    return /\.pdf$/i.test(f.name) || f.type === 'application/pdf';
  });
  var nombres = {};
  _mpdf.archivos.forEach(function (f) { nombres[f.name] = true; });
  nuevos.forEach(function (f) { if (!nombres[f.name]) _mpdf.archivos.push(f); });
  _mpdf.facturas = null; _mpdf.errores = [];
  input.value = '';
  _mpdfPintar();
}

function mpdfSoltar(ev) {
  ev.preventDefault();
  document.getElementById('mpdf-zona').classList.remove('mpdf-zona-activa');
  mpdfAgregar({ files: ev.dataTransfer.files, set value(v) {} });
}

function mpdfQuitar(i) {
  _mpdf.archivos.splice(i, 1);
  _mpdf.facturas = null; _mpdf.errores = [];
  _mpdfPintar();
}

async function mpdfTransformar() {
  var btn = document.getElementById('mpdf-btn-transformar');
  btn.disabled = true;
  var estado = document.getElementById('mpdf-estado');
  try {
    var lib = await _mpdfCargarPdfjs();
    var ok = [], errores = [];
    for (var i = 0; i < _mpdf.archivos.length; i++) {
      var f = _mpdf.archivos[i];
      estado.textContent = 'Leyendo ' + (i + 1) + ' de ' + _mpdf.archivos.length + ': ' + f.name + '…';
      try {
        var bytes = new Uint8Array(await f.arrayBuffer());
        var texto = await mpdfTextoDePdf(lib, bytes);
        ok.push(mpdfExtraerCampos(texto, f.name));
      } catch (e) {
        errores.push({ archivo: f.name, error: e.message || String(e) });
      }
    }
    _mpdf.facturas = mpdfOrdenar(ok);
    _mpdf.errores = errores;
    estado.textContent = '';
  } catch (e) {
    estado.textContent = 'Error: ' + e.message;
  } finally {
    btn.disabled = false;
    _mpdfPintar();
  }
}

function _mpdfJson() {
  return JSON.stringify(_mpdf.facturas, null, 2);
}

function mpdfDescargar() {
  var blob = new Blob([_mpdfJson()], { type: 'application/json' });
  var url = URL.createObjectURL(blob);
  var a = Object.assign(document.createElement('a'), { href: url, download: 'facturas_pibox_extraidas.json' });
  document.body.appendChild(a); a.click(); a.remove(); URL.revokeObjectURL(url);
}

// Sube el JSON con el mismo flujo del botón "Subir facturas" (subirFacturasMintic).
function mpdfSubir() {
  var archivo = new File([_mpdfJson()], 'facturas_pibox_extraidas.json', { type: 'application/json' });
  mpdfCerrar();
  subirFacturasMintic({ files: [archivo], value: '' });
}

function _mpdfIncompletas() {
  return (_mpdf.facturas || []).filter(function (f) {
    return !f.Numero_Factura || !f.NIT_Cliente || !f.Total_Pagar || !f.Fecha_Emision || !f.Fecha_Inicio_Periodo;
  }).length;
}

function _mpdfPintar() {
  var lista = document.getElementById('mpdf-lista');
  var hayArchivos = _mpdf.archivos.length > 0;
  lista.innerHTML = hayArchivos ? '<ul class="mpdf-archivos">' + _mpdf.archivos.map(function (f, i) {
    return '<li><span class="mpdf-pdf">PDF</span><span class="mpdf-nombre">' + _mpdfEsc(f.name) + '</span>' +
      '<span class="mpdf-peso">' + (f.size / 1024).toFixed(0) + ' KB</span>' +
      '<button type="button" class="mpdf-x" aria-label="Quitar ' + _mpdfEsc(f.name) + '" onclick="mpdfQuitar(' + i + ')">×</button></li>';
  }).join('') + '</ul>' : '';
  document.getElementById('mpdf-btn-transformar').style.display = hayArchivos ? '' : 'none';
  document.getElementById('mpdf-btn-transformar').textContent = _mpdf.facturas ? '⟳ Volver a transformar' : '⚙ Transformar a JSON';

  var res = document.getElementById('mpdf-resultado');
  var acc = document.getElementById('mpdf-acciones');
  if (!_mpdf.facturas) { res.innerHTML = ''; acc.style.display = 'none'; return; }
  var inc = _mpdfIncompletas();
  var total = _mpdf.facturas.reduce(function (s, f) { return s + (f.Total_Pagar || 0); }, 0);
  var filas = _mpdf.facturas.map(function (f) {
    var falta = !f.Numero_Factura || !f.NIT_Cliente || !f.Total_Pagar || !f.Fecha_Emision || !f.Fecha_Inicio_Periodo;
    return '<tr' + (falta ? ' class="mpdf-falta"' : '') + '><td>' + _mpdfEsc(f.Numero_Factura) + '</td><td>' + _mpdfEsc(f.NIT_Cliente) +
      '</td><td>' + _mpdfEsc(f.Cliente) + '</td><td>' + _mpdfEsc(f.Ciudad) + '</td><td>' + _mpdfEsc(f.Fecha_Emision) +
      '</td><td>' + _mpdfEsc(f.Periodo_Completo) + '</td><td class="num">$ ' + Number(f.Total_Pagar || 0).toLocaleString('es-CO') + '</td></tr>';
  }).join('');
  res.innerHTML =
    '<div class="mpdf-resumen">✓ ' + _mpdf.facturas.length + ' factura(s) convertida(s) · total a pagar $ ' + total.toLocaleString('es-CO') +
    (inc ? ' · <b>' + inc + ' con campos vacíos</b> (resaltadas: revisar el PDF)' : '') +
    (_mpdf.errores.length ? ' · <b>' + _mpdf.errores.length + ' no se pudieron leer</b>: ' + _mpdf.errores.map(function (e) { return _mpdfEsc(e.archivo); }).join(', ') : '') + '</div>' +
    '<div class="mpdf-tabla-wrap"><table class="mpdf-tabla"><thead><tr><th>Factura</th><th>NIT</th><th>Cliente</th><th>Ciudad</th>' +
    '<th>Emisión</th><th>Periodo</th><th class="num">Total a pagar</th></tr></thead><tbody>' + filas + '</tbody></table></div>';
  acc.style.display = _mpdf.facturas.length ? 'flex' : 'none';
}
