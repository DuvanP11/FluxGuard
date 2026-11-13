# app/services/revisiones/resumen.rb
# Lógica compartida de las revisiones manuales "Sin Novedad / Con Novedad".
#
# La usan los módulos que dejan al analista marcar cada caso (Conducta
# Inapropiada, Alertas Cárceles). Cada módulo tiene su propia tabla en
# ClickHouse — con la clave natural de su caso: en Conducta el caso es un día
# de chat, en Cárceles es un booking — pero las reglas del acumulado son las
# MISMAS y viven acá una sola vez:
#
#   · lista blanca → sujetos cuya última revisión fue 'sin_novedad'
#   · lista negra  → sujetos con al menos una 'con_novedad'
#   · silenciado   → UMBRAL_SILENCIO revisiones 'sin_novedad' SEGUIDAS; deja de
#                    reportarse. Una 'con_novedad' reinicia la racha y lo
#                    devuelve al reporte, aunque ya tuviera tres casos limpios.
#
# Entrada: array de hashes normalizados por cada módulo, con las claves
#   :sujeto      identificador del sujeto (lo que acumula la racha)
#   :caso        identificador del caso revisado (único por sujeto)
#   :orden       string ordenable cronológicamente (fecha del caso) — la racha
#                se cuenta en el orden en que ocurrieron los casos, no en el
#                que el analista los abrió
#   :resultado   'sin_novedad' | 'con_novedad'
#   :usuario :nota :revisado_en :nombre :ciudad

require "set"

module Revisiones
  module Resumen
    UMBRAL_SILENCIO = 3
    RESULTADOS      = %w[sin_novedad con_novedad].freeze

    # => { sujeto => { sin_novedad:, con_novedad:, racha_sin_novedad:, silenciado:,
    #                  ultimo_resultado:, ultimo_caso:, ultimo_usuario:, ultima_nota:,
    #                  nombre:, ciudad:, por_caso: { caso => {...} } } }
    def self.por_sujeto(revisiones)
      Array(revisiones).group_by { |r| r[:sujeto] }.transform_values { |revs| resumir(revs) }
    end

    def self.silenciados(resumen)
      resumen.each_with_object(Set.new) { |(sujeto, v), acc| acc << sujeto if v[:silenciado] }
    end

    # Las dos listas del módulo, ya ordenadas para pintar. `extra` deja a cada
    # módulo agregarle a cada fila lo suyo (tipo de sujeto, cárcel, etc.).
    def self.listas(resumen)
      blanca = []
      negra  = []
      resumen.each do |sujeto, v|
        fila = {
          sujeto:            sujeto,
          nombre:            v[:nombre],
          ciudad:            v[:ciudad],
          sin_novedad:       v[:sin_novedad],
          con_novedad:       v[:con_novedad],
          racha_sin_novedad: v[:racha_sin_novedad],
          silenciado:        v[:silenciado],
          ultimo_caso:       v[:ultimo_caso],
          ultimo_usuario:    v[:ultimo_usuario],
          ultima_nota:       v[:ultima_nota],
        }
        fila = yield(fila, v) if block_given?
        negra  << fila if v[:con_novedad].positive?
        blanca << fila if v[:ultimo_resultado] == "sin_novedad"
      end
      {
        blanca: blanca.sort_by { |f| [-f[:racha_sin_novedad], f[:nombre].to_s] },
        negra:  negra.sort_by  { |f| [-f[:con_novedad], f[:nombre].to_s] },
      }
    end

    def self.resumir(revs)
      ordenadas = revs.sort_by { |r| [r[:orden].to_s, r[:revisado_en].to_s] }
      ultima    = ordenadas.last
      racha     = 0
      ordenadas.each { |r| racha = r[:resultado] == "sin_novedad" ? racha + 1 : 0 }

      por_caso = ordenadas.each_with_object({}) do |r, h|
        h[r[:caso].to_s] = {
          resultado:   r[:resultado].to_s,
          usuario:     r[:usuario].to_s,
          nota:        r[:nota].to_s,
          revisado_en: r[:revisado_en].to_s,
        }
      end

      {
        sin_novedad:       ordenadas.count { |r| r[:resultado] == "sin_novedad" },
        con_novedad:       ordenadas.count { |r| r[:resultado] == "con_novedad" },
        racha_sin_novedad: racha,
        silenciado:        racha >= UMBRAL_SILENCIO,
        ultimo_resultado:  ultima[:resultado].to_s,
        ultimo_caso:       ultima[:caso].to_s,
        ultimo_usuario:    ultima[:usuario].to_s,
        ultima_nota:       ultima[:nota].to_s,
        # El nombre/ciudad más reciente que se haya guardado: los primeros casos
        # pueden venir sin el nombre resuelto.
        nombre:            ultimo_no_vacio(ordenadas, :nombre),
        ciudad:            ultimo_no_vacio(ordenadas, :ciudad),
        por_caso:          por_caso,
      }
    end

    def self.ultimo_no_vacio(ordenadas, campo)
      ordenadas.reverse.find { |r| r[campo].to_s != "" }&.dig(campo).to_s
    end

    def self.esc(v) = QueriesService.lit(v)
  end
end
