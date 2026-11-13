# app/services/carceles_co.rb
# Maestro geografico de establecimientos penitenciarios de Colombia para el
# submodulo "Alertas Carceles" (dentro del modulo Servicios Estafa).
#
# Fuente de verdad: config/carceles_co.json (regenerable con
# script/actualizar_carceles.py desde OpenStreetMap). Estructura:
#   { "_meta": {...},
#     "config":  { "margen_default_m": 50, "radio_default_m": 150 },
#     "carceles":[ { "nombre","ciudad","departamento","lat","lon",
#                    "radio_m","radio_bbox_m","poligonos":[[[lon,lat],...]] }, ... ] }
#
# CAMBIO v3.3.120 — deteccion por POLIGONO, no por circulo:
#   Antes cada carcel era un punto "aproximado" + un radio fijo. Las coordenadas
#   estaban desviadas hasta 3 km (El Buen Pastor) y el 100% de las alertas eran
#   falsos positivos: caian sobre avenidas, no sobre carceles.
#   Ahora cada establecimiento trae el POLIGONO real del predio (OSM) y la
#   deteccion es pointInPolygon(); el "margen" solo agrega tolerancia GPS
#   alrededor del predio (perimetro = radio equivalente + margen).
#
# CAMBIO v3.3.144 — establecimientos CERRADOS:
#   Una carcel que cerro sigue generando alertas si su predio queda en el JSON, y
#   son todas para descartar. Con "cerrado": true en su entrada, `lista` la
#   saltea y deja de entrar en la query. La entrada NO se borra: el nodo sigue en
#   OpenStreetMap como amenity=prison y una regeneracion lo traeria de vuelta;
#   conservandola con manual=true, el script la reinyecta ya excluida.
#
#   Lo que estaba en juego, medido contra produccion (semana 2026-08-11 -> 18):
#   la Carcel de Menores generaba 113 de las 203 alertas del submodulo — el 56%
#   del trabajo de revision era de un establecimiento cerrado. Al excluirla
#   quedan 90 y el conteo de las otras ocho carceles no se movio ni en una.
#
# El match real se hace en ClickHouse (ver QueriesService::Q_CARCELES); este
# loader expone `values_sql` para inyectar el listado como tabla inline: UNA
# FILA POR ANILLO, porque pointInPolygon() no funciona dentro de un lambda de
# arrayExists (CH 25.x: "Argument 1 must contain numeric tuple").
class CarcelesCo
  MARGEN_FALLBACK = 50  # metros de tolerancia GPS si el JSON no trae config
  RADIO_FALLBACK  = 150 # metros, radio de los establecimientos sin poligono

  class << self
    # Datos crudos del JSON (memoizado; recarga por mtime en dev).
    def data
      path  = config_path
      mtime = File.exist?(path) ? File.mtime(path).to_i : 0
      if @data.nil? || @mtime != mtime
        @data  = File.exist?(path) ? JSON.parse(File.read(path)) : { "config" => {}, "carceles" => [] }
        @mtime = mtime
      end
      @data
    end

    def cargado? = data["carceles"].is_a?(Array) && !data["carceles"].empty?

    # Margen (tolerancia GPS, metros). Un override valido (>0) tiene prioridad;
    # 0 / vacio = usar config.margen_default_m.
    def margen(override = nil)
      o = override.to_f
      return o if o.positive?
      (data.dig("config", "margen_default_m") || MARGEN_FALLBACK).to_f
    end

    # Compat con el nombre viejo del parametro (?radio=) y con la respuesta JSON.
    alias_method :radio_default, :margen

    # Lista de carceles con los radios ya resueltos (margen incluido).
    # => [{ nombre:, ciudad:, departamento:, lat:, lon:, radio:, radio_bbox:,
    #       poligonos: [[[lon,lat],...]], aprox: }, ...]
    def lista(margen_override = nil)
      m = margen(margen_override)
      (data["carceles"] || []).filter_map do |c|
        # v3.3.144: un establecimiento CERRADO no genera alertas. La entrada no se
        # borra del JSON a proposito: su nodo sigue en OpenStreetMap como
        # amenity=prison y la proxima regeneracion lo traeria de vuelta. Marcado
        # asi, preservar_manuales lo reinyecta ya excluido.
        next if c["cerrado"]

        lat = c["lat"].to_f
        lon = c["lon"].to_f
        next if lat.zero? || lon.zero?

        r      = (c["radio_m"]      || RADIO_FALLBACK).to_f
        r_bbox = (c["radio_bbox_m"] || r).to_f
        {
          nombre:       c["nombre"].to_s,
          ciudad:       c["ciudad"].to_s,
          departamento: c["departamento"].to_s,
          lat:          lat,
          lon:          lon,
          radio:        r + m,        # solo para el fallback circular (Ruby / sin poligono)
          radio_bbox:   r_bbox + m,   # prefiltro barato antes de pointInPolygon
          poligonos:    Array(c["poligonos"]).select { |p| p.is_a?(Array) && p.size >= 3 },
          aprox:        !!c["aprox"] || !!c["poligono_sintetico"],
        }
      end
    end

    def total(margen_override = nil) = lista(margen_override).size

    # Cuantos establecimientos hay marcados como cerrados. Se expone en la
    # respuesta del API para que el numero de "carceles monitoreadas" que ve
    # Monitoreo se pueda explicar sin abrir el JSON.
    def cerradas
      (data["carceles"] || []).select { |c| c["cerrado"] }.map { |c| c["nombre"].to_s }
    end

    # Fragmento SQL: tabla inline con el listado para CROSS JOIN en ClickHouse.
    # UNA FILA POR ANILLO (una carcel con 2 predios => 2 filas); la query
    # deduplica por booking_id, asi que no infla el conteo de alertas.
    def values_sql(margen_override = nil)
      m    = margen(margen_override)
      cols = "nombre String, ciudad String, departamento String, lat Float64, lon Float64, " \
             "margen Float64, radio_bbox Float64, aprox UInt8, poligono Array(Tuple(Float64, Float64))"
      filas = []
      lista(margen_override).each do |c|
        poligonos = c[:poligonos].presence || [circulo(c[:lat], c[:lon], c[:radio])]
        poligonos.each do |ring|
          pts = ring.map { |p| "(#{p[0].to_f},#{p[1].to_f})" }.join(",")
          filas << "('#{esc(c[:nombre])}','#{esc(c[:ciudad])}','#{esc(c[:departamento])}'," \
                   "#{c[:lat]},#{c[:lon]},#{m},#{c[:radio_bbox]},#{c[:aprox] ? 1 : 0},[#{pts}])"
        end
      end
      # Guarda: si no hay carceles, evita un values() vacio (SQL invalido).
      if filas.empty?
        return "SELECT '' AS nombre, '' AS ciudad, '' AS departamento, 0.0 AS lat, 0.0 AS lon, " \
               "0.0 AS margen, 0.0 AS radio_bbox, toUInt8(0) AS aprox, " \
               "CAST([] AS Array(Tuple(Float64, Float64))) AS poligono WHERE 0"
      end

      "SELECT nombre, ciudad, departamento, lat, lon, margen, radio_bbox, aprox, poligono " \
        "FROM values('#{cols}', #{filas.join(', ')})"
    end

    # Deteccion en Ruby para validaciones puntuales fuera de SQL. Devuelve la
    # carcel cuyo predio contiene el punto (o cuyo perimetro lo alcanza), o nil.
    # { nombre:, ciudad:, distancia_m:, en_predio: }
    def detectar(lat, lon, margen_override = nil)
      return nil if lat.to_f.zero? || lon.to_f.zero?
      mejor = nil
      lista(margen_override).each do |c|
        d       = haversine_m(lat.to_f, lon.to_f, c[:lat], c[:lon])
        next if d > c[:radio_bbox]
        dentro  = c[:poligonos].any? { |ring| punto_en_poligono?(lon.to_f, lat.to_f, ring) }
        next unless dentro || d <= c[:radio]
        cand = { nombre: c[:nombre], ciudad: c[:ciudad], departamento: c[:departamento],
                 distancia_m: d.round(1), en_predio: dentro }
        mejor = cand if mejor.nil? || (dentro && !mejor[:en_predio]) || d < mejor[:distancia_m]
      end
      mejor
    end

    private

    def config_path = Rails.root.join("config", "carceles_co.json").to_s
    def esc(s) = QueriesService.lit(s)

    # Circulo (poligono de 24 lados) de radio r alrededor del punto: fallback
    # para una carcel del JSON sin poligono. Circulo y NO cuadrado: las esquinas
    # de un cuadrado quedan a r*1.41 y en zonas densas eso son cientos de falsos
    # positivos.
    def circulo(lat, lon, r, n = 24)
      dlat = r / 110_540.0
      dlon = r / (111_320.0 * Math.cos(lat * Math::PI / 180))
      (0...n).map do |i|
        ang = 2 * Math::PI * i / n
        [lon + dlon * Math.cos(ang), lat + dlat * Math.sin(ang)]
      end
    end

    # Ray casting sobre el anillo [[lon,lat],...].
    def punto_en_poligono?(x, y, ring)
      dentro = false
      j = ring.size - 1
      ring.each_with_index do |(xi, yi), i|
        xj, yj = ring[j]
        if ((yi > y) != (yj > y)) && (x < (xj - xi) * (y - yi) / ((yj - yi).nonzero? || 1e-12) + xi)
          dentro = !dentro
        end
        j = i
      end
      dentro
    end

    # Distancia Haversine en metros entre dos coordenadas.
    def haversine_m(lat1, lon1, lat2, lon2)
      r = 6_371_000.0
      p1 = lat1 * Math::PI / 180
      p2 = lat2 * Math::PI / 180
      dp = (lat2 - lat1) * Math::PI / 180
      dl = (lon2 - lon1) * Math::PI / 180
      a = Math.sin(dp / 2)**2 + Math.cos(p1) * Math.cos(p2) * Math.sin(dl / 2)**2
      r * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
    end
  end
end
