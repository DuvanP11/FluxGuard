# lib/tasks/auditoria.rake
#
# Migración ÚNICA de picapmongoprod.auditoria_resoluciones (ClickHouse) a la
# colección auditoria_resoluciones de la Mongo del portal (AuditoriaResolucion).
# Contexto en app/models/auditoria_resolucion.rb.
#
# Se corre UNA vez dentro del pod del portal (tiene MONGODB_URI y la credencial
# de ClickHouse con SELECT; no necesita INSERT en ClickHouse):
#
#   rails auditoria:migrar_resoluciones DRY_RUN=1   # solo cuenta, no escribe
#   rails auditoria:migrar_resoluciones             # copia
#
# Es idempotente: cada fila copiada guarda su id de ClickHouse en `legacy_id` y
# lo que ya está se salta, así que repetirla (o correrla otra vez después de
# desplegar, por si alguien marcó algo en el medio) no duplica nada.
# Las marcas que se hicieron en ClickHouse mientras el portal ya escribía en
# Mongo no existen: desde el despliegue el portal deja de escribir allá.
#
# Si después de migrar todo cuadra, la tabla de ClickHouse queda como respaldo
# de solo lectura; no hace falta borrarla.

namespace :auditoria do
  desc "Copia auditoria_resoluciones de ClickHouse a Mongo (DRY_RUN=1 solo cuenta)"
  task migrar_resoluciones: :environment do
    dry   = ENV["DRY_RUN"] == "1"
    lote  = 1_000
    desde = 0
    leidas = copiadas = saltadas = 0

    loop do
      filas = ClickhouseClient.query(<<~SQL)
        SELECT id, tarifa_id, ambito, motivo, resuelto_por,
               toString(resuelto_en) AS resuelto_en, toString(actualizado_en) AS actualizado_en, activo
        FROM picapmongoprod.auditoria_resoluciones
        ORDER BY actualizado_en, id
        LIMIT #{lote} OFFSET #{desde}
      SQL
      break if filas.empty?

      leidas += filas.size
      ids = filas.map { |r| r["id"].to_s }
      ya  = AuditoriaResolucion.where(:legacy_id.in => ids).pluck(:legacy_id).to_set
      nuevas = filas.reject { |r| ya.include?(r["id"].to_s) }
      saltadas += filas.size - nuevas.size

      unless dry || nuevas.empty?
        AuditoriaResolucion.collection.insert_many(nuevas.map do |r|
          {
            "legacy_id"      => r["id"].to_s,
            "tarifa_id"      => r["tarifa_id"].to_s,
            "ambito"         => r["ambito"].to_s,
            "motivo"         => r["motivo"].to_s,
            "resuelto_por"   => r["resuelto_por"].to_s,
            "resuelto_en"    => Time.utc(*r["resuelto_en"].to_s.scan(/\d+/).map(&:to_i)),
            "actualizado_en" => Time.utc(*r["actualizado_en"].to_s.scan(/\d+/).map(&:to_i)),
            "activo"         => r["activo"].to_i,
          }
        end)
      end
      copiadas += nuevas.size
      desde += lote
    end

    puts "[auditoria:migrar_resoluciones] #{dry ? 'DRY RUN — ' : ''}leídas=#{leidas} " \
         "#{dry ? 'por copiar' : 'copiadas'}=#{copiadas} ya_estaban=#{saltadas}"
    puts "[auditoria:migrar_resoluciones] en Mongo hay #{AuditoriaResolucion.count} filas"
  end
end
