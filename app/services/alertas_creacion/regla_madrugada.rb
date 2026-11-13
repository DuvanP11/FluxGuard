# app/services/alertas_creacion/regla_madrugada.rb
# Regla 1 — Creaciones durante la madrugada.
# Dispara si el servicio se creó después de las 23:00 o antes de las 06:00.
# Aplica a TODOS los servicios Pibox B2B (cualquier cliente).
module AlertasCreacion
  class ReglaMadrugada < ReglaBase
    INICIO = 23 * 60   # 23:00
    FIN    = 6 * 60    # 06:00

    def codigo = "madrugada"
    def tipo   = "Madrugada"

    def evaluar(servicio)
      t = creado_en(servicio)
      return nil unless t
      min = t.hour * 60 + t.min
      return nil unless min >= INICIO || min < FIN

      alerta(
        descripcion: "Ojo: se están creando servicios en la madrugada.",
        severidad:   "alta",
        resultado:   "Creado en madrugada",
        hora_real:   format("%02d:%02d", t.hour, t.min),
      )
    end
  end
end
