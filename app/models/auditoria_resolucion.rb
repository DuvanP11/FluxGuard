# app/models/auditoria_resolucion.rb
#
# Marcas de Auditoría ("ya la ajusté", "ya le creé la tarifa", comisiones,
# créditos) y el estado del reporte de tarifas bajas a Google Chat.
#
# ── Por qué vive en Mongo y no en ClickHouse (2026-11-03) ────────────────────
# Antes era la tabla picapmongoprod.auditoria_resoluciones. ClickHouse es una
# base de CONSULTA (réplica): si se cae o se reconstruye, lo que el portal
# escribió ahí se pierde. Fernando (IT) pidió que lo que el portal ESCRIBE viva
# en su base propia (la misma Mongo de UsuarioPortal, MONGODB_URI) y no darle
# INSERT al usuario de ClickHouse. Sin ese INSERT el botón "Ya quedó ajustada"
# fallaba con ACCESS_DENIED (497) y la tarifa volvía a salir en el reporte.
#
# Se conserva a propósito la semántica de la tabla vieja: es APPEND-ONLY y la
# fila MÁS NUEVA por (tarifa_id, ambito) gana. Desmarcar es insertar otra fila
# con activo = 0. Así el resto del código no cambia de lógica, solo de motor.
#
# `legacy_id` guarda el id de la fila en ClickHouse cuando viene de la
# migración (rake auditoria:migrar_resoluciones), para poder repetirla sin
# duplicar.
class AuditoriaResolucion
  include Mongoid::Document

  store_in collection: "auditoria_resoluciones"

  # Ámbito del estado de Tarifas::ReporteChat. No es una marca de Auditoría:
  # load_resoluciones lo deja fuera para no cargar miles de filas de estado.
  AMBITO_CHAT = "chat_tarifas".freeze

  field :tarifa_id,      type: String
  field :ambito,         type: String
  field :motivo,         type: String,  default: ""
  field :resuelto_por,   type: String,  default: ""
  field :resuelto_en,    type: Time
  field :actualizado_en, type: Time
  field :activo,         type: Integer, default: 1
  field :legacy_id,      type: String

  index({ ambito: 1, tarifa_id: 1, actualizado_en: -1 })
  index({ legacy_id: 1 }, { sparse: true })

  class << self
    # Inserta UNA fila. `activo: 0` es "desmarcar".
    def registrar(tarifa_id:, ambito:, motivo: "", por: "", activo: 1)
      ahora = Time.now.utc
      create!(tarifa_id: tarifa_id.to_s, ambito: ambito.to_s, motivo: motivo.to_s,
              resuelto_por: por.to_s, resuelto_en: ahora, actualizado_en: ahora, activo: activo.to_i)
    end

    # Inserta varias filas de una vez. Cada una: { tarifa_id:, ambito:, motivo:, por: }.
    def registrar_varias(filas)
      return if filas.empty?

      ahora = Time.now.utc
      collection.insert_many(filas.map do |f|
        { "tarifa_id" => f[:tarifa_id].to_s, "ambito" => f[:ambito].to_s, "motivo" => f[:motivo].to_s,
          "resuelto_por" => f[:por].to_s, "resuelto_en" => ahora, "actualizado_en" => ahora, "activo" => 1 }
      end)
    end

    # { [tarifa_id, ambito] => {motivo:, por:, en:} } solo de las marcas ACTIVAS.
    # Gana la fila más nueva; si empatan en el instante, la de _id mayor (la
    # insertada después) — mejor que el argMax de ClickHouse, que desempataba
    # al azar.
    def vigentes
      ultimas = {}
      where(:ambito.ne => AMBITO_CHAT).order_by(actualizado_en: 1, _id: 1).each do |r|
        ultimas[[r.tarifa_id, r.ambito]] = r
      end
      ultimas.each_with_object({}) do |(clave, r), h|
        next unless r.activo.to_i == 1

        h[clave] = { motivo: r.motivo.to_s, por: r.resuelto_por.to_s, en: formato_fecha(r.resuelto_en, "%Y-%m-%d %H:%M") }
      end
    end

    # Estado del reporte de Chat: { clave => {motivo: <JSON>, fecha: "YYYY-MM-DD HH:MM:SS"} }
    # con la fila más nueva de cada tarifa. Se saltan las claves de control
    # ("diario|<día>", "mensual|<mes>"), que solo sirven para no reenviar.
    def estado_chat
      ultimas = {}
      where(ambito: AMBITO_CHAT).order_by(actualizado_en: 1, _id: 1).each do |r|
        next if r.tarifa_id.to_s.start_with?("diario|", "mensual|")

        ultimas[r.tarifa_id] = { motivo: r.motivo.to_s, fecha: formato_fecha(r.actualizado_en, "%Y-%m-%d %H:%M:%S") }
      end
      ultimas
    end

    def chat_ya_enviado?(clave)
      where(ambito: AMBITO_CHAT, tarifa_id: clave.to_s).exists?
    end

    private

    def formato_fecha(t, fmt)
      t ? t.utc.strftime(fmt) : ""
    end
  end
end
