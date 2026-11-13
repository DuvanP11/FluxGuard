# app/services/horarios_cv.rb
# Maestro de horarios de Cruz Verde (sedes) para la Regla 2 del submódulo
# "Alertas por Creación de Servicios".
#
# Fuente de verdad: config/horarios_cv.json (generado desde "Horarios CV.xlsx"
# con `rake horarios:import`). Estructura:
#   { "_meta": {...},
#     "sedes":   { "<key>": { "nombre_archivo":, "lv":{...}, "sab":, "dom":, "fest": } },
#     "aliases": { "<key_cuenta>": "<key_archivo>" }  # match fuzzy pre-resuelto
#   }
# Cada día es: { "tipo": "RANGO", "rangos": [[open_min, close_min], ...] } |
#              { "tipo": "24H" } | { "tipo": "CERRADO" } | { "tipo": "DESCONOCIDO" }
# Minutos = minutos desde medianoche (cierre a medianoche = 1440).
#
# La clave se calcula normalizando el nombre de la cuenta/sede (mismo algoritmo
# que el importador Python) para tolerar código numérico, "Cv"/"Cruz Verde",
# tildes y encoding.
class HorariosCv
  DIAS = %w[lv sab dom fest].freeze

  # Expansión de abreviaturas (DEBE coincidir con ABBR en script/horarios_cv_import.py,
  # o los lookups en runtime no encontrarán la clave generada en el JSON).
  ABBR = {
    "cll" => "calle", "cl" => "calle", "cra" => "carrera", "kra" => "carrera", "cr" => "carrera",
    "av" => "avenida", "avda" => "avenida", "avd" => "avenida", "bga" => "bucaramanga",
    "ctro" => "centro", "cc" => "", "ccial" => "", "centrocomercial" => "centro",
  }.freeze

  class << self
    # Datos crudos del JSON (memoizado). Recarga en dev por mtime.
    def data
      path = config_path
      mtime = File.exist?(path) ? File.mtime(path).to_i : 0
      if @data.nil? || @mtime != mtime
        @data  = File.exist?(path) ? JSON.parse(File.read(path)) : { "sedes" => {}, "aliases" => {} }
        @mtime = mtime
      end
      @data
    end

    def cargado? = data["sedes"].is_a?(Hash) && !data["sedes"].empty?

    # Normaliza un nombre de sede/cuenta a la clave canónica (paridad con el
    # importador Python: strip_accents → lower → quita código → Cv/Cruz Verde).
    def norm_key(name)
      return "" if name.nil?
      s = name.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "")
      s = s.downcase
      s = s.delete("�")
      s = s.sub(/\A\s*\d+\s*/, " ")
      s = s.sub(/\A\s*\d+/, " ")
      s = s.gsub("cruz verde", " ").gsub(" cv ", " ")
      s = s.sub(/\A\s*cv\b/, " ")
      s = s.gsub(/[^a-z0-9]+/, " ")
      s.split.map { |t| ABBR.fetch(t, t) }.reject(&:empty?).join(" ")
    end

    # Devuelve el hash de la sede (o nil si no está en el maestro).
    # Primero por CÓDIGO de sucursal: las cuentas se llaman "174 Cv Parque
    # Turbay" y el directorio trae `Cod. Suc` 174, que no depende de cómo se
    # escribió el nombre. Si no hay código o no está, por nombre normalizado y
    # luego por alias.
    def sede(name)
      sedes = data["sedes"] || {}
      if (cod = name.to_s[/\A\s*(\d+)(?!\d)/, 1]) && (kc = (data["codigos"] || {})[cod.sub(/\A0+(?=\d)/, "")])
        return sedes[kc] if sedes[kc]
      end
      k = norm_key(name)
      return nil if k.empty?
      sedes[k] || sedes[(data["aliases"] || {})[k]] || sede_por_codigo_final(name)
    end

    # "Cruz Verde Barrio Niza 1584": código al FINAL. Solo se acepta si la
    # tienda de ese código se llama como el resto del nombre; si no, "Calle
    # 127" terminaría con el horario de la sucursal 127.
    def sede_por_codigo_final(name)
      cod  = name.to_s[/(?<!\d)(\d{2,5})\s*\z/, 1] or return nil
      kc   = (data["codigos"] || {})[cod.sub(/\A0+(?=\d)/, "")] or return nil
      resto = norm_key(name.to_s.sub(/\d+\s*\z/, ""))
      kc.split(" #").first == resto ? data["sedes"][kc] : nil
    end

    # tipo de día para una fecha: 'fest' | 'sab' | 'dom' | 'lv'
    def tipo_dia(fecha)
      d = fecha.is_a?(Date) ? fecha : (fecha.respond_to?(:to_date) ? fecha.to_date : Date.parse(fecha.to_s))
      return "fest" if FestivosColombia.festivo?(d)
      case d.wday
      when 0 then "dom"
      when 6 then "sab"
      else        "lv"
      end
    end

    # Valida la CREACIÓN de un servicio contra el horario de su sede.
    # @param sede_name [String] nombre de la cuenta/sede (passenger.name)
    # @param fecha [Time/DateTime] momento de creación (ya en TZ Bogotá)
    # @return [Hash] resultado de la validación (ver claves abajo)
    def validar(sede_name, fecha)
      dia   = tipo_dia(fecha)
      s     = sede(sede_name)
      base  = {
        en_maestro:   !s.nil?,
        sede_maestro: s ? s["nombre_archivo"] : nil,
        tipo_dia:     dia,
        tipo:         nil,
        es_24h:       false,
        permitido:    nil,          # nil = no evaluable (sin horario / desconocido)
        horario_txt:  "—",
        minuto:       minuto_de(fecha),
      }
      return base.merge(motivo: "Sede sin horario en el maestro") unless s

      hd = s[dia] || { "tipo" => "DESCONOCIDO" }
      tipo = hd["tipo"]
      base[:tipo] = tipo

      case tipo
      when "24H"
        base.merge(es_24h: true, permitido: true, horario_txt: "24 horas", motivo: "Sede 24/7 (excluida)")
      when "CERRADO"
        base.merge(permitido: false, horario_txt: "Cerrada", motivo: "Sede cerrada este día según el maestro")
      when "RANGO"
        rangos = hd["rangos"] || []
        min    = base[:minuto]
        ok     = rangos.any? { |o, c| en_rango?(min, o, c) }
        base.merge(permitido: ok, horario_txt: rangos_txt(rangos),
                   motivo: ok ? "Dentro del horario permitido" : "Fuera del horario permitido de la sede")
      else
        base.merge(permitido: nil, horario_txt: "Sin definir", motivo: "Horario no definido para este día")
      end
    end

    # "06:00–17:00" (soporta turnos partidos: "09:00–13:00 / 14:00–17:00")
    def rangos_txt(rangos)
      return "—" if rangos.nil? || rangos.empty?
      rangos.map { |o, c| "#{hhmm(o)}–#{hhmm(c)}" }.join(" / ")
    end

    private

    def config_path = Rails.root.join("config", "horarios_cv.json").to_s

    def minuto_de(fecha)
      t = fecha.is_a?(Time) || fecha.is_a?(DateTime) ? fecha : Time.parse(fecha.to_s)
      t.hour * 60 + t.min
    rescue ArgumentError
      -1
    end

    # ¿minuto dentro de [open, close]? Soporta cruce de medianoche (close < open).
    def en_rango?(min, open, close)
      return false if min.negative?
      if close >= open
        min >= open && min <= close
      else # turno nocturno que cruza medianoche
        min >= open || min <= close
      end
    end

    def hhmm(min)
      m = min % 1440
      format("%02d:%02d", m / 60, m % 60)
    end
  end
end
