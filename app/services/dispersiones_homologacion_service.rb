# app/services/dispersiones_homologacion_service.rb
# v3.3.120 — Homologación de respuestas de rechazo (Validador de Dispersiones).
#
# Traduce el texto crudo que devuelve el proveedor (`daviplata_response`) a un
# mensaje accionable para el equipo de Monitoreo.
#
# ⚠️ SÓLO se homologan filas RECHAZADAS (status_cd = -1).
#   Motivo: la regla "respuesta vacía → Número de Cuenta errado" chocaría con los
#   Reembolsos, que por definición son status_cd=2 CON respuesta vacía (ver
#   Q_VALIDADOR_DISPERSIONES). Homologarlos los marcaría como error siendo que
#   son operaciones sanas. Si algún día se quieren homologar otros estados,
#   agregar el estado al guard de `.para` — no quitarlo.
#
# ⚠️ EL ORDEN DE `RULES` IMPORTA: gana la primera que matchea.
#   'Cuenta Invalida' es ambigua — significa "tipo de cuenta mal registrada"
#   para bancos tradicionales, pero "te pedimos celular y pusiste cuenta" para
#   Nequi/Daviplata. Por eso la regla de Nequi/Daviplata (más específica) va
#   ANTES que la genérica de tipo de cuenta.
#
# Para agregar una homologación nueva: sumá una Regla al array. No hace falta
# tocar el controller, el front ni el Excel.
class DispersionesHomologacionService
  STATUS_RECHAZADO = -1

  # Bancos donde el "número de cuenta" es en realidad un celular.
  BANCOS_CELULAR = %w[nequi daviplata].freeze

  Regla = Struct.new(:nombre, :match, :respuesta, keyword_init: true)

  # ctx (todos ya normalizados por `.contexto`):
  #   :respuesta      → daviplata_response en minúsculas y sin espacios extremos
  #   :banco          → name_bank en minúsculas
  #   :banco_celular? → true si el banco espera un celular (Nequi/Daviplata)
  #   :es_celular?    → true si el valor de N° Cuenta parece un celular CO
  RULES = [
    # ── Rechazo manual (Monitoreo) ── VA PRIMERO: no colisiona con nada y es el
    # más específico. La señal es el propio texto, que se autodenomina manual:
    # 'Reversión manual' (~4.3k filas) y 'Reverzada manual' (~1k, con el typo tal
    # cual viene de origen). Ambas variantes están vivas en prod → matchear las dos.
    # OJO: NO usar `reversal_user_id IS NOT NULL` como criterio sin verificar antes
    # que no venga poblado también en reversiones automáticas.
    Regla.new(
      nombre: "rechazo_manual_monitoreo",
      match: ->(c) { c[:respuesta].match?(/\brever(si[oó]n|zada)\s+manual\b/) },
      respuesta: 'Rechazado por Novedad "Comunicarse con Monitoreo".',
    ),

    # ── Caso 3B ── Nequi/Daviplata: pusieron una cuenta bancaria en vez del celular.
    # VA PRIMERO: se come el 'cuenta invalida' de Nequi/Daviplata antes que el Caso 1.
    Regla.new(
      nombre: "cuenta_errada_billetera",
      match: ->(c) { c[:banco_celular?] && c[:respuesta] == "cuenta invalida" && !c[:es_celular?] },
      respuesta: "Número de Cuenta errado (revisar el número agregado).",
    ),

    # ── Caso 3A ── Banco tradicional: pusieron un celular en vez de la cuenta.
    Regla.new(
      nombre: "cuenta_errada_banco",
      match: lambda { |c|
        !c[:banco_celular?] &&
          (c[:respuesta].empty? || c[:respuesta] == "producto no existe") &&
          c[:es_celular?]
      },
      respuesta: "Número de Cuenta errado (revisar el número agregado).",
    ),

    # ── Caso 1 ── Tipo de cuenta (Ahorros/Corriente) mal registrado.
    # 'tipo de cuenta errada' no venía en el spec original pero está vivo en prod
    # (~1.1k filas) y es una reformulación literal de lo mismo.
    Regla.new(
      nombre: "tipo_cuenta_errado",
      match: lambda { |c|
        ["prod dest no habilitado en banco dest 00",
         "cuenta invalida",
         "tipo de cuenta errada"].include?(c[:respuesta])
      },
      respuesta: "Tipo de Cuenta mal registrada.",
    ),

    # ── Caso 2 ── Documento mal registrado.
    Regla.new(
      nombre: "documento_errado",
      match: ->(c) { ["nit errado", "id. no coincide"].include?(c[:respuesta]) },
      respuesta: "Número de documento errado (revisar el número agregado).",
    ),
  ].freeze

  class << self
    # Devuelve la respuesta homologada para una fila, o nil si ninguna regla aplica
    # (→ el front muestra la respuesta cruda del proveedor).
    def para(row)
      return nil unless row["status_cd"].to_i == STATUS_RECHAZADO

      ctx = contexto(row)
      RULES.find { |r| r.match.call(ctx) }&.respuesta
    end

    # Enriquece las filas in-place con "respuesta_homologada".
    def enriquecer!(rows)
      rows.each { |r| r["respuesta_homologada"] = para(r) }
      rows
    end

    private

    def contexto(row)
      banco = row["name_bank"].to_s.strip.downcase
      {
        respuesta: row["daviplata_response"].to_s.strip.downcase,
        banco: banco,
        banco_celular?: BANCOS_CELULAR.any? { |b| banco.include?(b) },
        es_celular?: celular?(row["numero_cuenta"]),
      }
    end

    # Celular colombiano: 10 dígitos que arrancan en 3.
    # El chequeo del prefijo evita tomar por celular a una cuenta de ahorros de
    # 10 dígitos, que es un largo perfectamente común en varios bancos.
    def celular?(valor)
      digitos = valor.to_s.gsub(/\D/, "")
      digitos.length == 10 && digitos.start_with?("3")
    end
  end
end
