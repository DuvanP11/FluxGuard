#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Regenera config/carceles_co.json (maestro del submodulo "Alertas Carceles").

Por que existe: la version anterior del JSON tenia coordenadas escritas a mano
"aproximadas al punto central del establecimiento". Estaban desviadas entre 150 m
y 128 km (33 de 34 establecimientos), de modo que el modulo alertaba sobre
avenidas y barrios en vez de carceles: el 100% de las alertas eran falsos
positivos. Este script toma la geometria REAL de OpenStreetMap.

Que hace:
  1. Descarga de Overpass todos los amenity=prison de Colombia (nodos, ways y
     relations) con su geometria.
  2. Agrupa los elementos que estan a menos de 250 m entre si (un mismo penal
     suele estar mapeado 2-3 veces: predio, patio, edificio).
  3. Geocodificacion inversa (Nominatim) para municipio y departamento.
  4. Simplifica cada anillo (Douglas-Peucker, 8 m) y luego lo densifica a un
     vertice cada 40 m, para que la query pueda medir "distancia al predio"
     como distancia al vertice mas cercano con error <= 20 m.
  5. Escribe config/carceles_co.json.

Uso:
    python script/actualizar_carceles.py            # escribe config/carceles_co.json
    python script/actualizar_carceles.py --dry-run  # solo reporta

Requisitos: solo stdlib. Tarda ~4 min (Nominatim exige 1 req/s).
"""
import json, math, os, sys, time, urllib.parse, urllib.request

RAIZ    = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DESTINO = os.path.join(RAIZ, "config", "carceles_co.json")
UA      = "picap-monitoreo-carceles/1.0 (monitoreo@picap.io)"
OVERPASS = "https://overpass-api.de/api/interpreter"
NOMINATIM = "https://nominatim.openstreetmap.org/reverse"

CLUSTER_M   = 250.0   # elementos a menos de esto = mismo establecimiento
SIMPLIFY_M  = 8.0     # tolerancia Douglas-Peucker
DENSIFY_M   = 40.0    # separacion maxima entre vertices
RADIO_MIN_M = 60.0    # piso del radio equivalente
RADIO_SIN_POLIGONO_M = 150.0  # nodos OSM sin predio mapeado


def hav(a, b, c, d):
    R = 6371000.0
    p1, p2 = math.radians(a), math.radians(c)
    dp, dl = math.radians(c - a), math.radians(d - b)
    x = math.sin(dp/2)**2 + math.cos(p1)*math.cos(p2)*math.sin(dl/2)**2
    return R * 2 * math.atan2(math.sqrt(x), math.sqrt(1-x))


def overpass(query):
    data = urllib.parse.urlencode({"data": query}).encode()
    req = urllib.request.Request(OVERPASS, data=data, headers={"User-Agent": UA})
    for intento in range(3):
        try:
            return json.loads(urllib.request.urlopen(req, timeout=240).read().decode("utf-8"))
        except Exception as e:
            print(f"  Overpass fallo ({e}); reintento {intento+1}/3 en 30 s", file=sys.stderr)
            time.sleep(30)
    raise RuntimeError("Overpass no respondio")


def dp_simplify(pts, tol):
    if len(pts) < 4:
        return pts
    lat0 = sum(p[0] for p in pts)/len(pts)
    kx, ky = 111320*math.cos(math.radians(lat0)), 110540
    P = [(p[1]*kx, p[0]*ky) for p in pts]
    keep = [False]*len(P); keep[0] = keep[-1] = True
    stack = [(0, len(P)-1)]
    while stack:
        i, j = stack.pop()
        if j <= i+1:
            continue
        x1, y1 = P[i]; x2, y2 = P[j]
        dx, dy = x2-x1, y2-y1
        den = math.hypot(dx, dy) or 1e-9
        best, bi = -1, None
        for k in range(i+1, j):
            x0, y0 = P[k]
            dist = abs(dy*x0 - dx*y0 + x2*y1 - y2*x1)/den
            if dist > best:
                best, bi = dist, k
        if best > tol:
            keep[bi] = True
            stack += [(i, bi), (bi, j)]
    return [pts[i] for i in range(len(pts)) if keep[i]]


def circulo(lat, lon, r, n=24):
    """Poligono de n lados que aproxima un circulo de radio r (metros).

    Se usa cuando OSM solo tiene un punto del establecimiento. Un CUADRADO de
    lado 2r seria mas simple pero sus esquinas quedan a r*1.41: un 41% mas lejos
    que el radio declarado, y en zonas densas eso son cientos de falsos
    positivos (caso 'Carcel de Menores', Bogota).
    """
    dlat = r/110540.0
    dlon = r/(111320.0*math.cos(math.radians(lat)))
    return [[round(lon + dlon*math.cos(2*math.pi*i/n), 6),
             round(lat + dlat*math.sin(2*math.pi*i/n), 6)] for i in range(n)]


def densify(ring, maxlen):
    """ring: [[lon,lat],...] cerrado implicitamente."""
    out, n = [], len(ring)
    for i in range(n):
        lon1, lat1 = ring[i]; lon2, lat2 = ring[(i+1) % n]
        out.append([lon1, lat1])
        d = hav(lat1, lon1, lat2, lon2)
        if d > maxlen:
            k = int(d // maxlen)
            for j in range(1, k+1):
                t = j/(k+1)
                out.append([round(lon1+(lon2-lon1)*t, 6), round(lat1+(lat2-lat1)*t, 6)])
    return out


def area_m2(ring):
    if len(ring) < 3:
        return 0.0
    lat0 = sum(p[1] for p in ring)/len(ring)
    kx, ky = 111320*math.cos(math.radians(lat0)), 110540
    P = [(p[0]*kx, p[1]*ky) for p in ring]
    s = 0.0
    for i in range(len(P)):
        x1, y1 = P[i]; x2, y2 = P[(i+1) % len(P)]
        s += x1*y2 - x2*y1
    return abs(s)/2


def descargar():
    print("1/4 Descargando carceles de OpenStreetMap…")
    q = ('[out:json][timeout:180];area["ISO3166-1"="CO"][admin_level=2]->.a;'
         '(node["amenity"="prison"](area.a);way["amenity"="prison"](area.a);'
         'relation["amenity"="prison"](area.a););out geom tags;')
    els = overpass(q)["elements"]
    print(f"    {len(els)} elementos")
    items = []
    for e in els:
        t = e.get("tags", {})
        ring = []
        if e["type"] == "node":
            lat, lon = e["lat"], e["lon"]
        else:
            if "geometry" in e:
                ring = [[g["lon"], g["lat"]] for g in e["geometry"]]
                if len(ring) > 2 and ring[0] == ring[-1]:
                    ring = ring[:-1]
                ring = [[p[0], p[1]] for p in dp_simplify([(p[1], p[0]) for p in ring], SIMPLIFY_M)]
                ring = [[p[1], p[0]] for p in ring]
            elif "bounds" in e:   # relation sin geometria -> rectangulo bbox
                b = e["bounds"]
                ring = [[b["minlon"], b["minlat"]], [b["maxlon"], b["minlat"]],
                        [b["maxlon"], b["maxlat"]], [b["minlon"], b["maxlat"]]]
            if not ring:
                continue
            lat = sum(p[1] for p in ring)/len(ring)
            lon = sum(p[0] for p in ring)/len(ring)
        items.append({"nombre": t.get("name") or t.get("official_name") or "",
                      "ciudad_osm": t.get("addr:city", ""), "lat": lat, "lon": lon,
                      "ring": ring, "ref": f"{e['type']}/{e['id']}",
                      "aprox": e["type"] != "way"})
    return items


def agrupar(items):
    print("2/4 Agrupando elementos del mismo establecimiento…")
    par = list(range(len(items)))
    def find(x):
        while par[x] != x:
            par[x] = par[par[x]]; x = par[x]
        return x
    for i in range(len(items)):
        for j in range(i+1, len(items)):
            if abs(items[i]["lat"] - items[j]["lat"]) > 0.006:
                continue
            if hav(items[i]["lat"], items[i]["lon"], items[j]["lat"], items[j]["lon"]) <= CLUSTER_M:
                ri, rj = find(i), find(j)
                if ri != rj:
                    par[rj] = ri
    grupos = {}
    for i, it in enumerate(items):
        grupos.setdefault(find(i), []).append(it)
    print(f"    {len(items)} elementos -> {len(grupos)} establecimientos")
    return list(grupos.values())


def geocodificar(lat, lon):
    q = urllib.parse.urlencode({"lat": lat, "lon": lon, "format": "jsonv2",
                                "zoom": "12", "accept-language": "es"})
    req = urllib.request.Request(f"{NOMINATIM}?{q}", headers={"User-Agent": UA})
    try:
        a = json.loads(urllib.request.urlopen(req, timeout=30).read().decode("utf-8")).get("address", {})
    except Exception:
        return "", ""
    ciudad = (a.get("city") or a.get("town") or a.get("municipality")
              or a.get("village") or a.get("county") or "")
    for pref in ("Perimetro Urbano ", "Perímetro Urbano ", "Municipio de "):
        if ciudad.startswith(pref):
            ciudad = ciudad[len(pref):]
    if ciudad.endswith(" ciudad"):
        ciudad = ciudad[:-7]
    depto = a.get("state", "").replace("Bogotá, Distrito Capital", "Bogotá D.C.")
    return ciudad.strip(), depto.strip()


def construir(grupos):
    print("3/4 Geocodificando municipio/departamento (Nominatim, 1 req/s)…")
    carceles = []
    for n, miembros in enumerate(grupos, 1):
        lat = sum(m["lat"] for m in miembros)/len(miembros)
        lon = sum(m["lon"] for m in miembros)/len(miembros)
        anillos = [m["ring"] for m in miembros if len(m["ring"]) >= 3]
        area = sum(area_m2(r) for r in anillos)
        r_eq = math.sqrt(area/math.pi) if area > 0 else RADIO_SIN_POLIGONO_M
        r_bbox = max([hav(lat, lon, p[1], p[0]) for r in anillos for p in r] + [r_eq])
        sintetico = not anillos
        if sintetico:   # solo se conoce el punto: circulo de RADIO_SIN_POLIGONO_M
            anillos = [circulo(lat, lon, RADIO_SIN_POLIGONO_M)]
        nombres = sorted({m["nombre"] for m in miembros if m["nombre"]}, key=len, reverse=True)
        ciudad, depto = geocodificar(lat, lon)
        if not ciudad:
            ciudad = next((m["ciudad_osm"] for m in miembros if m["ciudad_osm"]), "")
        c = {
            "nombre": nombres[0] if nombres else "Establecimiento penitenciario (sin nombre en OSM)",
            "ciudad": ciudad, "departamento": depto,
            "lat": round(lat, 6), "lon": round(lon, 6),
            "radio_m": round(max(r_eq, RADIO_MIN_M)),
            "radio_bbox_m": round(max(r_bbox, RADIO_MIN_M)),
            "poligonos": [[[round(p[0], 6), round(p[1], 6)] for p in densify(r, DENSIFY_M)] for r in anillos],
            "osm": [m["ref"] for m in miembros],
            "aprox": all(m["aprox"] for m in miembros),
        }
        if len(nombres) > 1:
            c["alias"] = nombres[1:]
        if sintetico:
            c["poligono_sintetico"] = True
        carceles.append(c)
        print(f"    {n}/{len(grupos)} {c['nombre'][:44]} -> {ciudad}/{depto}", flush=True)
        time.sleep(1.1)
    carceles.sort(key=lambda x: (x["departamento"], x["ciudad"], x["nombre"]))
    return carceles


def preservar_manuales(carceles):
    """Reinyecta las entradas corregidas a mano (manual=true) del JSON actual.

    Sin esto, una regeneración pisaría las correcciones humanas: p.ej. 'Carcel de
    Menores' (Bogotá), cuyo nodo en OSM cae sobre el Colegio San José y se ajustó
    con la coordenada real del establecimiento.

    Ese mismo caso es hoy el ejemplo de por qué esto importa: la cárcel cerró y
    está marcada con "cerrado": true. Si se hubiera borrado del JSON en vez de
    marcarla, cada regeneración la traería de vuelta desde OSM —donde el nodo
    sigue existiendo como amenity=prison— y volvería a llenar de alertas inútiles
    el submódulo. Preservándola, entra ya excluida.
    """
    if not os.path.exists(DESTINO):
        return carceles
    try:
        actual = json.load(open(DESTINO, encoding="utf-8")).get("carceles", [])
    except Exception as e:
        print(f"  aviso: no pude leer el JSON actual ({e}); no se preservan manuales", file=sys.stderr)
        return carceles
    manuales = [c for c in actual if c.get("manual")]
    if not manuales:
        return carceles
    nombres = {c["nombre"] for c in manuales}
    # También por referencia de OSM: una entrada manual puede estar marcada como
    # cerrada, y si OSM le cambia el nombre al nodo el match por nombre falla y la
    # carcel cerrada volveria a entrar por la puerta de atras (con otro nombre).
    refs = {r for c in manuales for r in c.get("osm", [])}
    fusion = [c for c in carceles
              if c["nombre"] not in nombres and not (set(c.get("osm", [])) & refs)] + manuales
    cerradas = [c["nombre"] for c in manuales if c.get("cerrado")]
    print(f"    {len(manuales)} entrada(s) manual(es) preservada(s): {', '.join(sorted(nombres))}")
    if cerradas:
        print(f"    de esas, {len(cerradas)} marcada(s) como CERRADA(s) (no generan alertas): "
              f"{', '.join(sorted(cerradas))}")
    return fusion


def main():
    dry = "--dry-run" in sys.argv
    carceles = preservar_manuales(construir(agrupar(descargar())))
    cfg = {
        "_meta": {
            "descripcion": "Base geografica de establecimientos penitenciarios de Colombia para el submodulo 'Alertas Carceles'. Cada establecimiento trae el POLIGONO real del predio; la deteccion usa pointInPolygon (dentro del predio) + un margen de tolerancia GPS para el perimetro.",
            "fuente": "OpenStreetMap (Overpass, amenity=prison) + Nominatim para municipio/departamento. Anillos simplificados a 8 m y densificados a un vertice cada 40 m.",
            "actualizado": time.strftime("%Y-%m-%d"),
            "campos": {
                "lat/lon": "centroide del predio",
                "radio_m": "radio equivalente del predio (circulo de igual area)",
                "radio_bbox_m": "radio que cubre todo el predio; prefiltro antes de pointInPolygon",
                "poligonos": "anillos [lon,lat] del predio, densificados para medir distancia al borde",
                "aprox": "true = sin poligono real en OSM (nodo suelto): verificar las alertas a mano",
            },
            "instrucciones": "Regenerar con: python script/actualizar_carceles.py. El margen (tolerancia GPS) se pasa desde la UI; config.margen_default_m es el valor por defecto.",
        },
        "config": {"margen_default_m": 50, "radio_default_m": 150},
        "carceles": carceles,
    }
    print(f"4/4 {len(carceles)} establecimientos · "
          f"{sum(1 for c in carceles if c.get('poligono_sintetico'))} sin poligono real · "
          f"{sum(len(r) for c in carceles for r in c['poligonos'])} vertices")
    if dry:
        print("--dry-run: no se escribio nada")
        return
    with open(DESTINO, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=1)
    print(f"escrito {DESTINO}")


if __name__ == "__main__":
    main()
