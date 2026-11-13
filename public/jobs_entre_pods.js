// public/jobs_entre_pods.js — 2026-10-20
// El portal corre en varios pods y cada request cae en uno al azar, pero los
// jobs async viven en la memoria del pod que los lanzó. Un 404 en un
// /..._status/:job_id, o un 404/410 en una descarga ?download=1&job_id=, casi
// siempre es "este pod no lo tiene": se reintenta hasta dar con el dueño.
// Mismo criterio que el guardián de dashboard.js; esto es para las páginas
// sueltas de public/ que no cargan dashboard.js.
(function () {
  if (!window.fetch || window.__picapJobsEntrePods) return;
  window.__picapJobsEntrePods = true;
  var nativo = window.fetch.bind(window);
  function esUrlDeJob(url) {
    if (url.indexOf('/api/') === -1) return false;
    return /\/[a-z_]*status\/[0-9a-f]{16,}/.test(url) ||
           (/[?&]download=1(&|$)/.test(url) && /[?&]job_id=/.test(url));
  }
  window.fetch = function (input, init) {
    var url = typeof input === 'string' ? input : ((input && input.url) || '');
    if (!esUrlDeJob(url)) return nativo(input, init);
    var esDescarga = /[?&]download=1/.test(url), intentos = 0;
    function intentar() {
      return nativo(input, init).then(function (resp) {
        var otroPod = resp && (resp.status === 404 || (esDescarga && resp.status === 410));
        if (otroPod && ++intentos < 120) {
          return new Promise(function (res) { setTimeout(res, 500); }).then(intentar);
        }
        return resp;
      });
    }
    return intentar();
  };
})();
