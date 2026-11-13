# app/services/alertas_creacion/regla_base.rb
# Clase base del motor de reglas del submódulo "Alertas por Creación de Servicios".
#
# Cada regla subclasea esta clase y define #evaluar(servicio) devolviendo un Hash
# de alerta (o nil si el servicio no dispara la regla). Agregar una regla nueva =
# crear una subclase y registrarla en AlertasCreacion::Motor::REGLAS — sin tocar
# el resto del motor ni el controlador (escalable).
#
# `servicio` es una fila de QueriesService::Q_PIBOX_CREACION (Hash claves String).
module AlertasCreacion
  class ReglaBase
    # Identificador corto de la regla (para stats/filtros). Subclase lo define.
    def codigo    = raise(NotImplementedError, "#{self.class} debe definir #codigo")
    # Etiqueta legible del tipo de alerta.
    def tipo      = raise(NotImplementedError, "#{self.class} debe definir #tipo")

    # Devuelve Hash de alerta o nil. Subclase obligada.
    def evaluar(_servicio) = raise(NotImplementedError, "#{self.class} debe definir #evaluar")

    protected

    # Momento de creación (ya en TZ Bogotá desde la query) como Time.
    def creado_en(servicio)
      f = servicio["fecha_servicio"]
      f.is_a?(Time) ? f : Time.parse(f.to_s)
    rescue ArgumentError
      nil
    end

    # Construye el Hash de alerta normalizado.
    def alerta(descripcion:, severidad: "media", resultado: "", horario_permitido: "—", hora_real: "")
      {
        codigo:            codigo,
        tipo_alerta:       tipo,
        severidad:         severidad,
        descripcion:       descripcion,
        resultado:         resultado,
        horario_permitido: horario_permitido,
        hora_real:         hora_real,
      }
    end
  end
end
