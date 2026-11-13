# app/services/alertas/registro.rb
# Catálogo de reglas del Centro de Alertas. ÚNICO punto que "conoce" todas las
# reglas existentes. Agregar un módulo nuevo = crear la subclase en reglas/ y
# añadir una línea a REGLAS aquí. El motor (Alertas::Centro) NO se toca.
#
# En desarrollo Rails recarga las clases; por eso instanciamos on-demand en
# lugar de memoizar, así los cambios en las reglas se reflejan sin reboot.

module Alertas
  module Registro
    # Lista de clases de regla registradas. Orden = orden de evaluación.
    REGLAS = [
      Alertas::Reglas::ConductaInapropiadaSpike,
      Alertas::Reglas::CashOutPendientes,
      Alertas::Reglas::DispersionesRechazadas,
      Alertas::Reglas::PiboxFraude,
    ].freeze

    # Instancias de todas las reglas.
    def self.reglas
      REGLAS.map(&:new)
    end
  end
end
