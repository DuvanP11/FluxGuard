# app/services/festivos_colombia.rb
# Calculadora de festivos de Colombia (Ley 51 de 1983 — "Ley Emiliani").
#
# Regla general:
#   - Festivos de fecha fija: Año Nuevo, Trabajo, Independencia (20-jul),
#     Batalla de Boyacá (7-ago), Inmaculada (8-dic), Navidad (25-dic).
#   - Festivos "emilianos": se trasladan al LUNES siguiente si no caen en lunes.
#   - Festivos relativos a Pascua: Domingo de Ramos no es festivo; sí lo son
#     Jueves y Viernes Santo, y (trasladados a lunes) Ascensión (+43 días desde
#     Pascua → lunes), Corpus Christi (+64 → lunes), Sagrado Corazón (+71 → lunes).
#
# Uso:  FestivosColombia.festivo?(Date.new(2026, 1, 12))  # => true (Reyes trasladado)
#       FestivosColombia.del_anio(2026)                    # => [Date, ...]
#
# Sin dependencias externas; memoiza por año.
class FestivosColombia
  @cache = {}

  class << self
    def festivo?(date)
      d = date.is_a?(Date) ? date : Date.parse(date.to_s)
      del_anio(d.year).include?(d)
    rescue ArgumentError
      false
    end

    # Set de Date con todos los festivos del año (memoizado).
    def del_anio(anio)
      @cache[anio] ||= construir(anio)
    end

    private

    def construir(anio)
      fechas = []

      # ── Fijos ──
      fechas << Date.new(anio, 1, 1)    # Año Nuevo
      fechas << Date.new(anio, 5, 1)    # Día del Trabajo
      fechas << Date.new(anio, 7, 20)   # Independencia
      fechas << Date.new(anio, 8, 7)    # Batalla de Boyacá
      fechas << Date.new(anio, 12, 8)   # Inmaculada Concepción
      fechas << Date.new(anio, 12, 25)  # Navidad

      # ── Emilianos (se trasladan al lunes siguiente) ──
      fechas << emiliani(Date.new(anio, 1, 6))    # Reyes Magos
      fechas << emiliani(Date.new(anio, 3, 19))   # San José
      fechas << emiliani(Date.new(anio, 6, 29))   # San Pedro y San Pablo
      fechas << emiliani(Date.new(anio, 8, 15))   # Asunción de la Virgen
      fechas << emiliani(Date.new(anio, 10, 12))  # Día de la Raza
      fechas << emiliani(Date.new(anio, 11, 1))   # Todos los Santos
      fechas << emiliani(Date.new(anio, 11, 11))  # Independencia de Cartagena

      # ── Relativos a Pascua ──
      pascua = domingo_pascua(anio)
      fechas << pascua - 3   # Jueves Santo
      fechas << pascua - 2   # Viernes Santo
      fechas << emiliani(pascua + 43)  # Ascensión del Señor
      fechas << emiliani(pascua + 64)  # Corpus Christi
      fechas << emiliani(pascua + 71)  # Sagrado Corazón

      fechas.to_set
    end

    # Traslada al lunes siguiente si la fecha no cae en lunes (wday 1).
    def emiliani(date)
      date.wday == 1 ? date : date + ((8 - date.wday) % 7)
    end

    # Domingo de Pascua — algoritmo de Meeus/Jones/Butcher (calendario gregoriano).
    def domingo_pascua(anio)
      a = anio % 19
      b = anio / 100
      c = anio % 100
      d = b / 4
      e = b % 4
      f = (b + 8) / 25
      g = (b - f + 1) / 3
      h = (19 * a + b - d - g + 15) % 30
      i = c / 4
      k = c % 4
      l = (32 + 2 * e + 2 * i - h - k) % 7
      m = (a + 11 * h + 22 * l) / 451
      mes = (h + l - 7 * m + 114) / 31
      dia = ((h + l - 7 * m + 114) % 31) + 1
      Date.new(anio, mes, dia)
    end
  end
end
