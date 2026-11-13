# app/services/alertas_creacion/regla_horario_sede.rb
# Regla 2 — Creación fuera del horario permitido por sede.
# Valida cada servicio contra el maestro de horarios (HorariosCv), considerando
# el tipo de día (L-V / Sábado / Domingo / Festivo).
#
# Excepciones automáticas:
#   - Sedes 24/7 (marcadas "24 Horas"/"continuo 24 horas") → nunca alertan.
#   - Sedes sin horario en el maestro → no evaluables → no alertan.
#   - Días con horario "DESCONOCIDO"/"Por Confirmar" → no evaluables → no alertan.
# Genera alerta si el servicio se creó fuera del horario (o con la sede cerrada).
module AlertasCreacion
  class ReglaHorarioSede < ReglaBase
    def codigo = "horario_sede"
    def tipo   = "Horario Sede"

    def evaluar(servicio)
      t = creado_en(servicio)
      return nil unless t

      v = HorariosCv.validar(servicio["sede_nombre"], t)
      # Solo alerta cuando la validación es concluyente y NO permitida.
      return nil unless v[:permitido] == false

      desc = if v[:tipo] == "CERRADO"
               "Servicio creado con la sede CERRADA (#{etiqueta_dia(v[:tipo_dia])})."
             else
               "Servicio creado fuera del horario permitido para la sede " \
               "(#{etiqueta_dia(v[:tipo_dia])}: #{v[:horario_txt]})."
             end

      alerta(
        descripcion:       desc,
        severidad:         "alta",
        resultado:         v[:tipo] == "CERRADO" ? "Sede cerrada" : "Fuera de horario",
        horario_permitido: v[:horario_txt],
        hora_real:         format("%02d:%02d", t.hour, t.min),
      )
    end

    private

    def etiqueta_dia(td)
      { "lv" => "Lun–Vie", "sab" => "Sábado", "dom" => "Domingo", "fest" => "Festivo" }[td] || td
    end
  end
end
