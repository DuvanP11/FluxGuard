# -*- coding: utf-8 -*-
"""
Importador del maestro de horarios de Cruz Verde.

Convierte el Excel de horarios -> config/horarios_cv.json (consumido por
app/services/horarios_cv.rb). Reejecutar cada vez que cambie el xlsx.

Acepta dos formatos (se detecta solo):
  - "Directorio CV <mes> <año>.xlsx" (desde ago-2026): UNA fila por tienda con
    `Cod. Suc`, `Nombre Sucursal` y apertura/cierre por L-V, sábado, domingo y
    festivos. Las horas vienen como hora de Excel o como texto
    ("8:00:00 p. m."). Genera además `codigos`: Cod. Suc -> clave, para cruzar
    las cuentas que se llaman "174 Cv Parque Turbay".
  - "Horarios CV.xlsx" (formato viejo, hoja BD con un bloque por tipo de día).

Uso:
    python script/horarios_cv_import.py [ruta_al_xlsx] [ruta_sedes_reales.json]

  - ruta_al_xlsx: por defecto  ~/Downloads/Horarios CV.xlsx
  - ruta_sedes_reales.json (opcional): salida JSONCompact de una consulta CH con
    los nombres de sede reales (passengers.name) para pre-resolver aliases fuzzy.
    Si se omite, no se generan aliases (solo match exacto por clave normalizada).

Requiere: openpyxl  (pip install openpyxl)
"""
import openpyxl, json, re, unicodedata, difflib, sys, os

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
XLSX = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser(r'~\Downloads\Horarios CV.xlsx')
SEDES = sys.argv[2] if len(sys.argv) > 2 else None
OUT = os.path.join(REPO, 'config', 'horarios_cv.json')

def strip_accents(s):
    return ''.join(c for c in unicodedata.normalize('NFD', s) if unicodedata.category(c) != 'Mn')

# Expansión de abreviaturas comunes (debe coincidir con HorariosCv::ABBR en Ruby).
# Token -> reemplazo ('' = se elimina el token).
ABBR = {
    'cll': 'calle', 'cl': 'calle', 'cra': 'carrera', 'kra': 'carrera', 'cr': 'carrera',
    'av': 'avenida', 'avda': 'avenida', 'avd': 'avenida', 'bga': 'bucaramanga',
    'ctro': 'centro', 'cc': '', 'ccial': '', 'centrocomercial': 'centro',
}

def norm_key(name):
    """clave canónica de una sede (debe coincidir con HorariosCv.norm_key en Ruby)."""
    if name is None: return ''
    s = strip_accents(str(name)).lower().replace('�', '')
    s = re.sub(r'^\s*\d+\s*', ' ', s)
    s = re.sub(r'^\s*\d+', ' ', s)
    s = s.replace('cruz verde', ' ').replace(' cv ', ' ')
    s = re.sub(r'^\s*cv\b', ' ', s)
    s = re.sub(r'[^a-z0-9]+', ' ', s)
    toks = [ABBR.get(t, t) for t in s.split()]
    return ' '.join(t for t in toks if t)

def _digitos(k):
    return set(re.findall(r'\d+', k))

CERRADO = {'cerrado', 'cerrados', 'cerrada temporalmente', 'suspendida la atencion'}
H24 = {'24 horas', '24 horas solo urgencias', 'continuo 24 horas', 'contiunuo 24 horas'}
DESCONO = {'por confirmar', 'total general', '', 'none'}

def _one_time_to_min(tok):
    t = strip_accents(tok).lower().strip()
    t = t.replace('.', ':') if re.match(r'^\d{1,2}\.\d{2}', t) else t
    t = re.sub(r'a\s*\.?\s*m\.?', 'am', t)
    t = re.sub(r'p\s*\.?\s*m\.?', 'pm', t)
    m = re.search(r'(\d{1,2})\s*:\s*(\d{2})\s*(am|pm)?', t)
    if not m:
        m2 = re.search(r'(\d{1,2})\s*(am|pm)', t)
        if not m2: return None
        h, mi, ap = int(m2.group(1)), 0, m2.group(2)
    else:
        h, mi, ap = int(m.group(1)), int(m.group(2)), m.group(3)
    if ap == 'am' and h == 12: h = 0
    elif ap == 'pm' and h != 12: h += 12
    return h * 60 + mi

def parse_cell(raw, es_cierre=False):
    if raw is None: return ('DESCONOCIDO', None)
    if hasattr(raw, 'hour') and hasattr(raw, 'minute'):          # datetime.time/datetime
        v = raw.hour * 60 + raw.minute
        if es_cierre and v == 0: v = 24 * 60
        return ('OK', [v])
    s = re.sub(r'\s+', ' ', strip_accents(str(raw)).lower().strip())
    if s in H24: return ('24H', None)
    if s in CERRADO or s.startswith('cerr'): return ('CERRADO', None)   # "Cerrdo", "Cerrado temporalmente"
    # Hora suelta con segundos: "8:00:00 p. m." / "8:30:00:00 p. m." (typo del
    # archivo). El a.m./p.m. va al final, DESPUÉS de los segundos: el parser de
    # rangos de abajo no lo ve y leería las 8 p. m. como 8 a. m.
    m = re.match(r'^(\d{1,2}):(\d{2})(?::\d{2})*\s*([ap])\s*\.?\s*m\.?$', s)
    if m:
        h, mi, ap = int(m.group(1)), int(m.group(2)), m.group(3)
        if ap == 'a' and h == 12: h = 0
        elif ap == 'p' and h != 12: h += 12
        v = h * 60 + mi
        if es_cierre and v == 0: v = 24 * 60
        return ('OK', [v])
    if s in DESCONO: return ('DESCONOCIDO', None)
    partes = s.split(' a ') if (' a ' in s and ' y ' not in s) else re.split(r'\s+y\s+', s)
    mins = []
    for p in partes:
        v = _one_time_to_min(p)
        if v is not None:
            if es_cierre and v == 0: v = 24 * 60
            mins.append(v)
    return ('OK', mins) if mins else ('DESCONOCIDO', None)

def _celda_dia(ap_raw, ci_raw):
    est_a, ma = parse_cell(ap_raw, False)
    est_c, mc = parse_cell(ci_raw, True)
    if est_a == '24H' or est_c == '24H':
        return {'tipo': '24H'}
    if est_a == 'CERRADO' or est_c == 'CERRADO':
        return {'tipo': 'CERRADO'}
    if est_a == 'OK' and est_c == 'OK' and ma and mc:
        n = min(len(ma), len(mc))
        return {'tipo': 'RANGO', 'rangos': [[ma[i], mc[i]] for i in range(n)]}
    return {'tipo': 'DESCONOCIDO'}

def build_directorio(ws):
    """Formato "Directorio CV": una fila por tienda. Devuelve (maestro, codigos)."""
    rows = list(ws.iter_rows(values_only=True))
    head = [strip_accents(str(h or '')).lower() for h in rows[0]]
    col = lambda *pal: next(i for i, h in enumerate(head) if all(p in h for p in pal))
    i_cod, i_nom = col('cod'), col('nombre')
    dias = {'lv': 'lunes', 'sab': 'sabado', 'dom': 'domingo', 'fest': 'festivo'}
    cols = {d: (col('apertura', w), col('cierre', w)) for d, w in dias.items()}
    maestro, codigos = {}, {}
    for r in rows[1:]:
        nombre = r[i_nom]
        k = norm_key(nombre)
        if not k: continue
        # Dos tiendas distintas pueden normalizar igual ("Tequendama" y "CC
        # Tequendama": el "cc" se descarta). La primera queda con la clave
        # limpia; la otra con sufijo del código, y se alcanza por `codigos`.
        if k in maestro and r[i_cod] not in (None, ''):
            k = '%s #%s' % (k, str(r[i_cod]).strip())
        maestro[k] = {'nombre_archivo': str(nombre).strip()}
        if r[i_cod] not in (None, ''):
            maestro[k]['codigo'] = str(r[i_cod]).strip()
            codigos[maestro[k]['codigo']] = k
        for d, (ca, cc) in cols.items():
            maestro[k][d] = _celda_dia(r[ca], r[cc])
    return maestro, codigos

def build_maestro():
    """Devuelve (maestro, codigos). `codigos` solo existe en el formato Directorio."""
    wb = openpyxl.load_workbook(XLSX, data_only=True)
    if 'BD' not in wb.sheetnames:
        return build_directorio(wb.worksheets[0])
    ws = wb['BD']
    rows = list(ws.iter_rows(values_only=True))[2:]
    bloques = {'lv': (0, 1, 2), 'sab': (4, 5, 6), 'dom': (8, 9, 10), 'fest': (12, 13, 14)}
    maestro = {}
    for dia, (ca, cc, cn) in bloques.items():
        for r in rows:
            nombre = r[cn]
            if nombre in (None, '') or str(nombre).strip().lower() in ('total general',): continue
            k = norm_key(nombre)
            if not k: continue
            maestro.setdefault(k, {'nombre_archivo': str(nombre).strip(),
                                   'lv': None, 'sab': None, 'dom': None, 'fest': None})
            maestro[k][dia] = _celda_dia(r[ca], r[cc])
    return maestro, {}

def build_aliases(maestro):
    if not SEDES or not os.path.exists(SEDES): return {}
    reales = [r[0] for r in json.load(open(SEDES))['data']]
    claves = list(maestro.keys())
    aliases = {}
    for nm in reales:
        k = norm_key(nm)
        if not k or k in maestro: continue
        # Guarda de dígitos: descarta candidatos con números distintos
        # (evita "itagui calle 51" -> "itagui calle 50", sede equivocada).
        cands = difflib.get_close_matches(k, claves, n=5, cutoff=0.80)
        elegido = next((c for c in cands if _digitos(c) == _digitos(k)), None)
        if elegido and elegido != k:
            aliases[k] = elegido
    return aliases

def conservar_anterior(maestro):
    """Del JSON vigente conserva (a) los aliases cuyo destino sigue existiendo y
    (b) las tiendas que ya no vienen en el archivo nuevo, marcadas como
    `origen: maestro anterior`. Sin (b), una tienda que cambió de nombre o que
    el directorio omitió quedaría "sin horario" y dejaría de evaluarse en
    silencio."""
    if not os.path.exists(OUT): return {}, 0
    viejo = json.load(open(OUT, encoding='utf-8'))
    agregadas = 0
    for k, v in (viejo.get('sedes') or {}).items():
        if k not in maestro:
            v = dict(v); v['origen'] = 'maestro anterior'
            maestro[k] = v
            agregadas += 1
    aliases = {a: t for a, t in (viejo.get('aliases') or {}).items() if t in maestro and a not in maestro}
    return aliases, agregadas

if __name__ == '__main__':
    maestro, codigos = build_maestro()
    nuevas = len(maestro)
    aliases_viejos, conservadas = conservar_anterior(maestro)
    aliases = dict(aliases_viejos, **build_aliases(maestro))
    salida = {
        '_meta': {'fuente': os.path.basename(XLSX), 'sedes': len(maestro), 'aliases': len(aliases),
                  'codigos': len(codigos), 'sedes_del_archivo': nuevas,
                  'sedes_conservadas_del_anterior': conservadas,
                  'dia_tipos': ['lv', 'sab', 'dom', 'fest'],
                  'nota': 'minutos desde medianoche; tipo: RANGO|24H|CERRADO|DESCONOCIDO'},
        'sedes': maestro, 'aliases': aliases, 'codigos': codigos,
    }
    json.dump(salida, open(OUT, 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
    print('OK -> %s  (sedes=%d [archivo %d + anteriores %d], aliases=%d, codigos=%d)'
          % (OUT, len(maestro), nuevas, conservadas, len(aliases), len(codigos)))
