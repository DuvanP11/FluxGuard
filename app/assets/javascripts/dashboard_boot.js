// Extraído de dashboard.html.erb. Se carga BLOQUEANTE (sin defer) a propósito:
// el wrapper de fetch debe estar instalado antes que cualquier otro script,
// y las paletas deben aplicarse antes del primer pintado (si no, flash de tema).

// ══════════════════════════════════════════════════════════════════════════
// Wrapper global de fetch — inyecta X-Token (líneas 1563-1578)
// ══════════════════════════════════════════════════════════════════════════
// Wrapper global de fetch — inyecta X-Token en cualquier URL que contenga
// '/api/'. Soluciona el problema de los HTTP 401 cuando alguna función
// llama a `fetch(url)` directamente sin pasar por apiFetch() ni agregar
// el header manualmente. Originalmente vivía en dashboard.html.erb de
// picap-inc; lo subimos a DuvanP11 para que los repos no se desincronicen.
//
// v3.3.154: si quien llama YA puso un X-Token explícito, se respeta. Antes el
// Object.assign lo pisaba con el de localStorage y eso dejaba inservible el
// rescate de sesión de dashboard.js (_rescatarConTokenPrevio), que existe justo
// para reintentar con OTRO token cuando el de localStorage quedó envenenado: la
// confirmación viajaba con el token malo, respondía 401 y al usuario lo mandaba
// al login igual. Sin token explícito, todo sigue como antes.
const _origFetch = window.fetch;
function _yaTraeToken(h) {
  if (!h) return false;
  try {
    if (typeof Headers !== 'undefined' && h instanceof Headers) return h.has('X-Token');
    if (Array.isArray(h)) return h.some(par => String(par && par[0]).toLowerCase() === 'x-token');
    return Object.keys(h).some(k => k.toLowerCase() === 'x-token');
  } catch (_) { return false; }
}
window.fetch = function(url, opts) {
  opts = opts || {};
  const tk = localStorage.getItem('picap_token') || '';
  if (tk && String(url).includes('/api/') && !_yaTraeToken(opts.headers)) {
    opts.headers = Object.assign({}, opts.headers || {}, {'X-Token': tk});
  }
  return _origFetch(url, opts);
};

// ══════════════════════════════════════════════════════════════════════════
// Paletas de color + modo claro/oscuro (líneas 1579-1676)
// ══════════════════════════════════════════════════════════════════════════
// ── Selector de paleta de colores + modo claro/oscuro (cualquier usuario) ───
// base = chrome (sidebar/topbar) + acentos, igual en ambos modos.
// dark/light = area de contenido (fondo, cards, textos).
// Default = 'morado' + 'light' => identico al look actual; nada cambia salvo
// que el usuario elija otra paleta o el modo oscuro (se recuerda por navegador).
(function(){
  const PALETTES = {
    morado:    {nombre:'Morado',    icon:'🔮',
      base:{'sidebar':'#4a0e8f','sidebar2':'#3d0b79','top1':'#4a0e8f','top2':'#6b21a8','top3':'#7c3aed','purple':'#6b21a8','purple2':'#7c3aed','purple-md':'#a78bfa'},
      light:{'bg':'#f0ecf8','surface':'#ffffff','surface2':'#ede9f5','border':'#d8d0ec','purple-lt':'#ede9f5','text1':'#1e1333','text2':'#6b5f8a','text3':'#a89fc0'},
      dark:{'bg':'#140a24','surface':'#1d1133','surface2':'#281944','border':'#3a2a5c','purple-lt':'#241638','text1':'#ece4fb','text2':'#a594cf','text3':'#665a8a'}},
    oceano:    {nombre:'Océano',    icon:'🌊',
      base:{'sidebar':'#0c3a52','sidebar2':'#082a3d','top1':'#0c3a52','top2':'#0e6e8e','top3':'#0891b2','purple':'#0e6e8e','purple2':'#0891b2','purple-md':'#38bdf8'},
      light:{'bg':'#ebf3f9','surface':'#ffffff','surface2':'#e6f1f8','border':'#cfe3ef','purple-lt':'#e6f1f8','text1':'#0c2230','text2':'#456480','text3':'#7099b5'},
      dark:{'bg':'#08151f','surface':'#0f1f2e','surface2':'#16293c','border':'#1f3a52','purple-lt':'#101e2c','text1':'#dcecf7','text2':'#6f9bbd','text3':'#33526b'}},
    esmeralda: {nombre:'Esmeralda', icon:'🌿',
      base:{'sidebar':'#0c4733','sidebar2':'#083527','top1':'#0c4733','top2':'#0f7a52','top3':'#10b981','purple':'#0f7a52','purple2':'#10b981','purple-md':'#34d399'},
      light:{'bg':'#ebf5ef','surface':'#ffffff','surface2':'#e7f4ec','border':'#cfe8da','purple-lt':'#e7f4ec','text1':'#0c2419','text2':'#3f6e54','text3':'#6ba789'},
      dark:{'bg':'#081610','surface':'#0e2118','surface2':'#152d20','border':'#1f4030','purple-lt':'#0f2519','text1':'#dcf2e6','text2':'#6fb593','text3':'#33664c'}},
    atardecer: {nombre:'Atardecer', icon:'🌅',
      base:{'sidebar':'#7a3312','sidebar2':'#5c2510','top1':'#7a3312','top2':'#c2410c','top3':'#ea580c','purple':'#c2410c','purple2':'#ea580c','purple-md':'#fb923c'},
      light:{'bg':'#f9f0e8','surface':'#ffffff','surface2':'#f9ede2','border':'#eedccb','purple-lt':'#f9ede2','text1':'#2a1810','text2':'#7a5236','text3':'#bd9270'},
      dark:{'bg':'#1a0f08','surface':'#26160d','surface2':'#341f14','border':'#4a2e1d','purple-lt':'#241710','text1':'#f7e6d8','text2':'#c79a80','text3':'#7a5436'}},
    rosa:      {nombre:'Rosa',      icon:'🌸',
      base:{'sidebar':'#7a1d4f','sidebar2':'#5c163b','top1':'#7a1d4f','top2':'#a02666','top3':'#d6357f','purple':'#a02666','purple2':'#d6357f','purple-md':'#f472b6'},
      light:{'bg':'#f9eef3','surface':'#ffffff','surface2':'#f9e8f0','border':'#eed3e1','purple-lt':'#f9e8f0','text1':'#2a1420','text2':'#7a4866','text3':'#bd87a6'},
      dark:{'bg':'#1a0a13','surface':'#26101c','surface2':'#341628','border':'#4a2038','purple-lt':'#240f1d','text1':'#f7dcea','text2':'#c780a0','text3':'#7a3656'}},
    pizarra:   {nombre:'Pizarra',   icon:'⚙️',
      base:{'sidebar':'#1e293b','sidebar2':'#0f172a','top1':'#1e293b','top2':'#334155','top3':'#475569','purple':'#475569','purple2':'#64748b','purple-md':'#94a3b8'},
      light:{'bg':'#f1f5f9','surface':'#ffffff','surface2':'#eef2f7','border':'#dde3ec','purple-lt':'#eef2f7','text1':'#0f172a','text2':'#475569','text3':'#94a3b8'},
      dark:{'bg':'#0b1220','surface':'#131c2e','surface2':'#1c2740','border':'#2a3a57','purple-lt':'#16203a','text1':'#e2e8f2','text2':'#8a9bb5','text3':'#52617d'}},
  };
  const KEY = 'picap_palette';
  const MODE_KEY = 'picap_mode';
  const DEFAULT = 'morado';
  function currentId(){ return (localStorage.getItem(KEY) in PALETTES) ? localStorage.getItem(KEY) : DEFAULT; }
  function currentMode(){ return localStorage.getItem(MODE_KEY) === 'dark' ? 'dark' : 'light'; }
  function applyVars(id, mode){
    const p = PALETTES[id] || PALETTES[DEFAULT];
    const r = document.documentElement;
    const vars = Object.assign({}, p.base, p[mode] || p.light);
    for (const [k,v] of Object.entries(vars)) r.style.setProperty('--'+k, v);
    // Gancho para CSS que depende del modo: html[data-mode="dark"] ...
    r.dataset.mode = (mode === 'dark') ? 'dark' : 'light';
  }
  // Aplicar de inmediato (antes de que se pinte el contenido)
  applyVars(currentId(), currentMode());

  function renderOptions(){
    const cont = document.getElementById('palette-options');
    if (!cont) return;
    const cur = currentId();
    const mode = currentMode();
    const toggle = `<div class="palette-mode" role="group" aria-label="Modo claro u oscuro">
        <button class="palette-mode-btn${mode==='light'?' active':''}" onclick="__setMode('light')">☀️ Claro</button>
        <button class="palette-mode-btn${mode==='dark'?' active':''}" onclick="__setMode('dark')">🌙 Oscuro</button>
      </div>`;
    const opts = Object.entries(PALETTES).map(([id,p]) => {
      const m = p[mode] || p.light;
      const sw = [p.base['top2'], p.base['purple2'], m['surface'], m['bg']]
        .map(c => `<span class="palette-sw" style="background:${c}"></span>`).join('');
      return `<div class="palette-opt${id===cur?' active':''}" data-pal="${id}" onclick="__setPalette('${id}')">
        <span class="palette-icon">${p.icon}</span>
        <span class="palette-name">${p.nombre}</span>
        <span class="palette-swatches">${sw}</span>
      </div>`;
    }).join('');
    cont.innerHTML = toggle + opts;
  }
  window.__setPalette = function(id){
    if (!(id in PALETTES)) return;
    localStorage.setItem(KEY, id);
    applyVars(id, currentMode());
    document.querySelectorAll('.palette-opt').forEach(el =>
      el.classList.toggle('active', el.dataset.pal === id));
  };
  window.__setMode = function(mode){
    mode = (mode === 'dark') ? 'dark' : 'light';
    localStorage.setItem(MODE_KEY, mode);
    applyVars(currentId(), mode);
    renderOptions();
    window.dispatchEvent(new CustomEvent('picap:mode', { detail: mode }));
  };
  window.togglePaletteMenu = function(e){
    e.stopPropagation();
    const d = document.getElementById('palette-dropdown');
    if (!d) return;
    const willOpen = !d.classList.contains('open');
    document.getElementById('user-dropdown')?.classList.remove('open');
    d.classList.toggle('open', willOpen);
    if (willOpen) renderOptions();
  };
  window.closePaletteMenu = function(){
    document.getElementById('palette-dropdown')?.classList.remove('open');
  };
  document.addEventListener('click', () => closePaletteMenu());
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', renderOptions);
  else renderOptions();
})();

