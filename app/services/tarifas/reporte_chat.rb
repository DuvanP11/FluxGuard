# app/services/tarifas/reporte_chat.rb
# Reporte de Tarifas Bajas en Google Chat (espacio "Reporte de Tarifas Bajas").
#
# Modos, todos desde `rake tarifas:reporte_chat`:
#   · diario    (todos los días a las 10 a. m. Bogotá) → publica TODAS las tarifas
#                 bajas, de TODOS los KAM (y de los clientes sin KAM), una tarjeta
#                 por tarifa con quién es su KAM, en un hilo del día. Las que
#                 estaban bajas en el reporte anterior y ya no lo están salen como
#                 "✅ Tarifa ajustada". Es la actualización del canal: un CronJob
#                 diario a las 10:00 de Bogotá con MODO=diario (ver tarifas.rake).
#   · verificar (OPCIONAL, sólo si el CronJob corre cada hora: 7 a. m. a 8 p. m.)
#                 → mira las tarifas ya reportadas como bajas y avisa apenas una
#                 aparece bien, sin esperar al diario del día siguiente.
#   · avance / cierre → informe gerencial (cuánto se reportó, % ajustado y
#                 % pendiente). Sale con el diario el día 30 (o el último del
#                 mes) y el día 5 como cierre del mes anterior.
#
# La clasificación es la de Auditoría → Tarifas (misma tabla de referencia,
# misma tolerancia de $300), vía AuditoriaController.tarifas_auditadas: la
# pantalla, el Excel y el chat dicen lo mismo.
#
# ⚠️ La réplica de fare_configs llega a ClickHouse con horas de atraso (la
# tarifa de grupo profusion se editó 19:38 y entró a las 23:50 del mismo día).
# Por eso el botón "Ya quedó ajustada" NO da la tarifa por buena: la marca, y
# el ✅ sale cuando la réplica muestra el valor nuevo.
#
# El estado (qué se reportó como bajo y qué ya se confirmó) vive en la colección
# auditoria_resoluciones de la Mongo del portal (AuditoriaResolucion), junto a
# las marcas de Auditoría, con un ámbito propio (AMBITO) para no mezclarse con
# las marcas de "ya la ajusté". Una fila por CAMBIO de estado, con el detalle
# en `motivo` (JSON). Antes vivía en ClickHouse, que es solo de consulta y
# además le negaba el INSERT a dperilla.
# La URL del webhook es un SECRETO (trae key + token): variable de entorno,
# nunca en el repo ni en los logs. Sin variable → no-op.

require "net/http"
require "json"
require "securerandom"

module Tarifas
  module ReporteChat
    ENV_WEBHOOK = "GOOGLE_CHAT_WEBHOOK_TARIFAS".freeze
    AMBITO      = AuditoriaResolucion::AMBITO_CHAT

    # YA NO FILTRA: el reporte incluye las tarifas bajas de TODOS los comerciales
    # y de los clientes sin KAM. Esto sólo cambia cómo se ROTULA un KAM cuando el
    # nombre de la base no es el que se quiere ver. Va por commercial_manager_id y
    # no por nombre: la cuenta KAM "Pibox" (la maneja Duvan Perilla, 2.921
    # clientes) convive con otros "… Pibox" (Manuel Cuesto Pibox Corp, Pipe Pibox).
    KAM_ETIQUETA = { "5d2e17aa43cf630053538a77" => "Pibox" }.freeze
    SIN_KAM      = "Sin KAM asignado".freeze
    POR_KAM_MAX  = 25   # filas de la tabla "Por KAM" del resumen; el resto se agrupa

    HORA_DIARIO        = 10
    HORAS_VERIFICACION = (7..20).freeze
    BOGOTA             = "-05:00".freeze
    VENTANA_DIAS       = 180
    POR_MENSAJE        = 10
    DIA_AVANCE         = 30
    DIA_CIERRE         = 5
    MESES = %w[enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre].freeze

    AVATAR    = "#{EmailService::APP_URL}/images/tarifas_chat_avatar.png".freeze
    # Clientes con tarifa baja que no usan la app (foto del 2026-10-30, la armó
    # Comercial aparte). Si se reemplaza el archivo, cambiar el enlace acá.
    SHEET_SIN_USO = "https://docs.google.com/spreadsheets/d/1wtXwe12yEy3Zq4XJXU3pt0nGzLHY2GjhlaFUdm4GFKM/edit".freeze
    TRUMP_URL = "https://trump.picap.app/trump/pibox/dashboard/companies/%s/fares_v2".freeze

    ETIQUETA_VALOR = {
      "distancia" => "Tarifa Mínima Observada",
      "horas"     => "Tarifa por Hora Observada",
      "paquete"   => "Tarifa por Paquete Observada",
    }.freeze
    MODALIDAD = { "distancia" => "Distancia", "horas" => "Por Hora", "paquete" => "Paquetes" }.freeze
    VEHICULO  = { "moto" => "Moto", "carry" => "Carry", "nhr" => "NHR" }.freeze

    module_function

    # ── Entrada del rake ─────────────────────────────────────────────────────
    def ejecutar(modo: "auto", forzar: false)
      return { ok: false, motivo: "sin #{ENV_WEBHOOK}" } if webhook.empty?

      ahora = Time.now.getlocal(BOGOTA)
      if modo == "auto"
        modo = if ahora.hour == HORA_DIARIO then "diario"
               elsif HORAS_VERIFICACION.cover?(ahora.hour) then "verificar"
               else return { ok: true, modo: "fuera_de_horario" }
               end
      end

      case modo
      when "diario"
        res = reporte_diario(ahora, forzar)
        mensual = tipo_mensual(ahora)
        mensual ? res.merge(mensual: informe_mensual(ahora, mensual, forzar)) : res
      when "verificar" then verificar(ahora)
      when "avance", "cierre" then informe_mensual(ahora, modo, forzar)
      else { ok: false, motivo: "modo inválido: #{modo}" }
      end
    end

    # El 30 (o el último día, en los meses más cortos) sale el avance del mes;
    # el 5, el cierre del mes anterior. Los dos con el diario de las 10 a. m.
    def tipo_mensual(ahora)
      ultimo = Date.new(ahora.year, ahora.month, -1).day
      return "avance" if ahora.day == [DIA_AVANCE, ultimo].min
      return "cierre" if ahora.day == DIA_CIERRE

      nil
    end

    # ── Botón "Ya quedó ajustada" (AuditoriaController#marcar_tarifa_ajustada)
    # La resolución ya quedó guardada; acá se mira si la réplica ya lo refleja.
    def marcada_desde_chat(tarifa_id:, modalidad:, usuario:)
      return { estado: "sin_webhook" } if webhook.empty?

      r = filas_tarifas(busqueda: tarifa_id).find { |f| f[:tarifa_id] == tarifa_id && f[:modalidad] == modalidad }
      return { estado: "no_encontrada" } if r.nil?

      express = express_por_tarifa([tarifa_id])
      if r[:clase] == "tarifa_baja"
        publicar({ text: "🔧 *#{usuario}* marcó como ajustada la tarifa `#{tarifa_id}` de *#{r[:cliente]}* " \
                       "(#{tipo(r, express)}). La base todavía muestra #{pesos(r[:valor])} " \
                       "contra un piso de #{pesos(r[:umbral])}: el ✅ sale solo cuando se actualice " \
                       "(puede tardar unas horas)." })
        { estado: "pendiente", valor: r[:valor], umbral: r[:umbral] }
      else
        publicar({ cardsV2: [tarjeta_ajustada(r, express, usuario)] })
        guardar([fila_estado(r, "ok")])
        { estado: "ok", valor: r[:valor], umbral: r[:umbral] }
      end
    end

    # ── Modos ────────────────────────────────────────────────────────────────
    def reporte_diario(ahora, forzar)
      dia = ahora.strftime("%Y-%m-%d")
      return { ok: true, modo: "diario", skipped: :ya_enviado } if !forzar && ya_enviado?("diario|#{dia}")

      filas   = filas_tarifas
      bajas   = filas.select { |r| r[:clase] == "tarifa_baja" }
                     .sort_by { |r| [-r[:n_servicios], r[:cliente], r[:tarifa_id]] }
      previo  = estado_previo
      previas = previo.select { |_, e| e["estado"] == "baja" }
      ajustadas, eliminadas = cerradas(previas, filas)
      express = express_por_tarifa((bajas + ajustadas).map { |r| r[:tarifa_id] }.uniq)
      hilo    = "tarifas-bajas-#{dia}"

      publicar({ cardsV2: [tarjeta_resumen(ahora, bajas, ajustadas)] }, hilo: hilo)
      ajustadas.each_slice(POR_MENSAJE) { |g| publicar({ cardsV2: g.map { |r| tarjeta_ajustada(r, express) } }, hilo: hilo) }
      # Sólo las que tienen servicios en la ventana llevan tarjeta: las demás
      # (clientes que no usan la app) se cuentan en el resumen y van al Sheet.
      bajas.select { |r| r[:n_servicios] > 0 }
           .each_slice(POR_MENSAJE) { |g| publicar({ cardsV2: g.map { |r| tarjeta_baja(r, express) } }, hilo: hilo) }

      # Sólo las bajas NUEVAS: las que ya estaban bajas no cambiaron de estado.
      guardar(bajas.reject { |r| previo.dig(r[:clave_resolucion], "estado") == "baja" }.map { |r| fila_estado(r, "baja") } +
              ajustadas.map { |r| fila_estado(r, "ok") } +
              eliminadas.map { |k, e| [k, e["tarifa_id"], e["id_company"], e["cliente"], e["modalidad"], "eliminada", 0, 0] } +
              [["diario|#{dia}", "", "", "", "", "envio_diario", bajas.size, 0]])
      { ok: true, modo: "diario", bajas: bajas.size, ajustadas: ajustadas.size, eliminadas: eliminadas.size }
    end

    def verificar(_ahora)
      previas = estado_previo.select { |_, e| e["estado"] == "baja" }
      return { ok: true, modo: "verificar", pendientes: 0 } if previas.empty?

      ajustadas, eliminadas = cerradas(previas, filas_tarifas)
      express = express_por_tarifa(ajustadas.map { |r| r[:tarifa_id] })
      ajustadas.each_slice(POR_MENSAJE) { |g| publicar({ cardsV2: g.map { |r| tarjeta_ajustada(r, express) } }) }
      guardar(ajustadas.map { |r| fila_estado(r, "ok") } +
              eliminadas.map { |k, e| [k, e["tarifa_id"], e["id_company"], e["cliente"], e["modalidad"], "eliminada", 0, 0] })
      { ok: true, modo: "verificar", pendientes: previas.size, ajustadas: ajustadas.size, eliminadas: eliminadas.size }
    end

    # Informe gerencial: todo lo que se ha reportado como bajo desde que arrancó
    # el reporte, cuánto ya se ajustó y cuánto falta. "avance" mira el mes en
    # curso; "cierre" (el 5) cierra el mes anterior.
    def informe_mensual(ahora, tipo, forzar)
      periodo = tipo == "cierre" ? (ahora.to_date << 1) : ahora.to_date
      clave   = "mensual|#{tipo}|#{periodo.strftime('%Y-%m')}"
      return { ok: true, modo: tipo, skipped: :ya_enviado } if !forzar && ya_enviado?(clave)

      estado = estado_previo
      return { ok: true, modo: tipo, skipped: :sin_historial } if estado.empty?

      por_clave = filas_tarifas.each_with_object({}) { |r, h| h[r[:clave_resolucion]] = r }
      publicar({ cardsV2: [tarjeta_mensual(ahora, tipo, periodo, estado, por_clave)] })
      guardar([[clave, "", "", "", "", "envio_mensual", estado.size, 0]])
      { ok: true, modo: tipo, reportadas: estado.size }
    end

    def tarjeta_mensual(ahora, tipo, periodo, estado, por_clave)
      total      = estado.size
      ajustadas  = estado.count { |_, e| e["estado"] == "ok" }
      pendientes = estado.count { |_, e| e["estado"] == "baja" }
      eliminadas = estado.count { |_, e| e["estado"] == "eliminada" }
      mes        = periodo.strftime("%Y-%m")
      del_mes    = estado.count { |_, e| e["estado"] == "ok" && e["fecha"].to_s.start_with?(mes) }
      nombre_mes = "#{MESES[periodo.month - 1]} #{periodo.year}"

      resumen = [
        "<b>#{total}</b> tarifas reportadas como bajas desde que arrancó el reporte",
        "✅ <b>#{ajustadas}</b> ajustadas (<b>#{pct(ajustadas, total)}</b>)",
        "⏳ <b>#{pendientes}</b> pendientes (<b>#{pct(pendientes, total)}</b>)",
        eliminadas.positive? ? "🗑️ #{eliminadas} ya no existen (#{pct(eliminadas, total)})" : nil,
        "",
        "#{barra(ajustadas, total)}  #{pct(ajustadas, total)} ajustado",
        "Ajustadas en #{nombre_mes}: <b>#{del_mes}</b>",
      ].compact

      # Los atributos (vehículo, ciudad, modalidad, servicios) salen de la fila
      # actual de cada tarifa; las que ya no existen sólo cuentan en el resumen.
      vivas = estado.map { |k, e| [e, por_clave[k]] }.reject { |_, r| r.nil? }
      segmento = ->(r) { "#{VEHICULO[r[:tipo_vh]] || r[:tipo_servicio]} · #{r[:tier] == 'ciudades' ? 'Ciudades' : 'Bogotá-Nacional'}" }
      tabla = lambda do |clave_de|
        vivas.group_by { |_, r| clave_de.call(r) }
             .map { |nombre, g| [nombre, g.size, g.count { |e, _| e["estado"] == "ok" }] }
             .sort_by { |_, n, _| -n }
             .map { |nombre, n, ok| "<b>#{nombre}</b> — #{n} · ✅ #{ok} (#{pct(ok, n)}) · ⏳ #{n - ok}" }
      end

      pend = vivas.select { |e, _| e["estado"] == "baja" }.map(&:last)
      top = pend.group_by { |r| [r[:cliente], kam(r)] }
                .map { |(c, k), g| [c, k, g.size, g.map { |r| r[:n_servicios] }.max] }
                .sort_by { |_, _, n, s| [-s, -n] }.first(10)
                .map { |c, k, n, s| "<b>#{c}</b> (KAM #{k}) — #{n} tarifa#{'s' if n > 1} · #{s} servicios en 6 meses" }

      titulo = tipo == "cierre" ? "Cierre de #{nombre_mes}" : "Avance de #{nombre_mes}"
      secciones = [
        { widgets: [{ textParagraph: { text: resumen.join("<br>") } }] },
        { header: "Por vehículo y ciudad", widgets: [{ textParagraph: { text: tabla.call(segmento).join("<br>") } }] },
        { header: "Por modalidad", widgets: [{ textParagraph: { text: tabla.call(->(r) { MODALIDAD[r[:modalidad]] || r[:modalidad] }).join("<br>") } }] },
        { header: "Por KAM (administrador comercial)", widgets: [{ textParagraph: { text: tabla.call(->(r) { kam(r) }).first(POR_KAM_MAX).join("<br>") } }] },
      ]
      secciones << { header: "Clientes con más tarifas pendientes", widgets: [{ textParagraph: { text: top.join("<br>") } }] } if top.any?
      secciones << { widgets: [{ buttonList: { buttons: [boton("Ver Auditoría de Tarifas en el portal", EmailService::APP_URL)] } }] }

      { cardId: "mensual-#{tipo}",
        card: { header: { title: "📊 Tarifas bajas · #{titulo}",
                          subtitle: "Corte #{ahora.strftime('%d/%m/%Y %H:%M')} · Todos los KAM",
                          imageUrl: AVATAR, imageType: "CIRCLE" },
                sections: secciones } }
    end

    def pct(n, total)
      total.to_i.zero? ? "0%" : "#{(n * 100.0 / total).round}%"
    end

    def barra(n, total, ancho = 10)
      llenos = total.to_i.zero? ? 0 : (n * ancho.to_f / total).round
      ("🟩" * llenos) + ("⬜" * (ancho - llenos))
    end

    # De las que estaban bajas: cuáles ya no lo están (filas actuales) y cuáles
    # desaparecieron del universo (tarifa borrada o el cliente cambió de KAM).
    def cerradas(previas, filas)
      por_clave = filas.each_with_object({}) { |r, h| h[r[:clave_resolucion]] = r }
      ajustadas  = []
      eliminadas = []
      previas.each do |clave, e|
        r = por_clave[clave]
        if r.nil? then eliminadas << [clave, e]
        elsif r[:clase] != "tarifa_baja" then ajustadas << r
        end
      end
      [ajustadas, eliminadas]
    end

    # ── Datos ────────────────────────────────────────────────────────────────
    # TODAS las tarifas auditadas, de cualquier KAM (antes se filtraba a la cuenta
    # "Pibox"). El KAM de cada una viaja en la fila (name_manager).
    def filas_tarifas(busqueda: "")
      hoy = Time.now.getlocal(BOGOTA).to_date
      Api::AuditoriaController
        .tarifas_auditadas(desde: (hoy - VENTANA_DIAS).to_s, hasta: hoy.to_s, busqueda: busqueda)
    end

    # Administrador comercial (KAM) de la cuenta, para mostrarlo en el chat.
    def kam(r)
      KAM_ETIQUETA[r[:commercial_manager].to_s] || nombre_kam(r[:name_manager])
    end

    def nombre_kam(nombre)
      n = nombre.to_s.strip
      n.empty? || n == "Sin comercial" ? SIN_KAM : n
    end

    # express_service no viaja en Q_AUDITORIA_TARIFAS: se pide aparte, sólo
    # para las tarifas que se van a publicar. true = Same Day ("Express").
    def express_por_tarifa(ids)
      return {} if ids.empty?

      lista = ids.map { |i| "'#{QueriesService.lit(i)}'" }.join(",")
      ClickhouseClient.query(<<~SQL).each_with_object({}) { |r, h| h[r["id"]] = r["express"].to_s }
        SELECT _id AS id, toString(argMax(express_service, _sdc_batched_at)) AS express
        FROM picapmongoprod.fare_configs
        WHERE _id IN (#{lista})
        GROUP BY _id
      SQL
    end

    # { clave => {"estado", "tarifa_id", "id_company", "cliente", "modalidad", "fecha"} }
    # con el último estado de cada tarifa reportada.
    def estado_previo
      AuditoriaResolucion.estado_chat.each_with_object({}) do |(clave, e), h|
        h[clave] = (JSON.parse(e[:motivo]) rescue {}).merge("fecha" => e[:fecha])
      end
    end

    def ya_enviado?(clave)
      AuditoriaResolucion.chat_ya_enviado?(clave)
    end

    def fila_estado(r, estado)
      [r[:clave_resolucion], r[:tarifa_id], r[:id_company], r[:cliente], r[:modalidad], estado,
       r[:valor].to_f, r[:esperado].to_f]
    end

    def guardar(filas)
      return if filas.empty?

      AuditoriaResolucion.registrar_varias(filas.map do |c, t, i, cl, m, e, v, x|
        detalle = { estado: e, tarifa_id: t, id_company: i, cliente: cl, modalidad: m,
                    valor: v.to_f, esperado: x.to_f }.to_json
        { tarifa_id: c, ambito: AMBITO, motivo: detalle, por: "reporte_chat" }
      end)
    end

    # ── Tarjetas (cardsV2) ───────────────────────────────────────────────────
    # El formato lo definió Comercial: Reporte / ID Company / ID Tarifa / Tipo /
    # Tarifa Mínima Observada / KAM.
    def tarjeta_baja(r, express)
      widgets = [
        campo("Reporte", "Tarifa Baja"),
        campo("ID Company", r[:id_company]),
        campo("ID Tarifa", r[:tarifa_id]),
        campo("Tipo", tipo(r, express)),
        campo(ETIQUETA_VALOR[r[:modalidad]] || "Valor Observado", pesos(r[:valor])),
        campo("KAM (administrador comercial)", kam(r)),
      ]
      if r[:resuelto]
        widgets << { textParagraph: { text: "🔧 <i>Marcada como ajustada por #{r[:resuelto][:por]} " \
                                            "(#{r[:resuelto][:en]}). La base todavía no lo refleja.</i>" } }
      end
      widgets << { buttonList: { buttons: [
        boton("Abrir en Trump", format(TRUMP_URL, r[:id_company])),
        boton("✅ Ya quedó ajustada", "#{EmailService::APP_URL}/tarifa_ajustada/?t=#{r[:tarifa_id]}&m=#{r[:modalidad]}"),
      ] } }
      { cardId: "baja-#{r[:tarifa_id]}-#{r[:modalidad]}",
        card: { header: { title: r[:cliente], subtitle: "🔻 Tarifa baja · KAM #{kam(r)}", imageUrl: AVATAR, imageType: "CIRCLE" },
                sections: [{ widgets: widgets }] } }
    end

    def tarjeta_ajustada(r, express, usuario = nil)
      widgets = [
        campo("Reporte", "✅ Tarifa Ajustada"),
        campo("ID Company", r[:id_company]),
        campo("ID Tarifa", r[:tarifa_id]),
        campo("Tipo", tipo(r, express)),
        campo((ETIQUETA_VALOR[r[:modalidad]] || "Valor Observado").sub("Observada", "Actual"),
              "#{pesos(r[:valor])}  ·  piso #{pesos(r[:umbral])}"),
        campo("KAM (administrador comercial)", kam(r)),
      ]
      widgets << { textParagraph: { text: "<i>Confirmada al marcarla #{usuario}.</i>" } } if usuario
      { cardId: "ok-#{r[:tarifa_id]}-#{r[:modalidad]}",
        card: { header: { title: r[:cliente], subtitle: "✅ Quedó bien · KAM #{kam(r)}", imageUrl: AVATAR, imageType: "CIRCLE" },
                sections: [{ widgets: widgets }] } }
    end

    def tarjeta_resumen(ahora, bajas, ajustadas)
      con_uso, sin_uso = bajas.partition { |r| r[:n_servicios] > 0 }
      clientes = ->(rs) { rs.map { |r| r[:id_company] }.uniq.size }
      lineas = [
        "<b>#{bajas.size}</b> tarifas bajas en <b>#{clientes.(bajas)}</b> clientes",
        "🔻 <b>#{con_uso.size}</b> con servicios en los últimos 6 meses (#{clientes.(con_uso)} clientes): " \
        "van en este hilo, ordenadas por volumen.",
        "💤 <b>#{sin_uso.size}</b> de clientes sin servicios en 6 meses (#{clientes.(sin_uso)} clientes): " \
        "no llevan tarjeta, están en el Sheet.",
        ajustadas.any? ? "✅ <b>#{ajustadas.size}</b> ajustadas desde el último reporte" : nil,
      ].compact
      widgets = [{ textParagraph: { text: lineas.join("<br>") } }]
      widgets << { buttonList: { buttons: [boton("Clientes sin uso (Sheet)", SHEET_SIN_USO)] } } if sin_uso.any?
      secciones = [{ widgets: widgets }]
      por_kam = resumen_por_kam(bajas)
      secciones << { header: "Por KAM (administrador comercial)", widgets: [{ textParagraph: { text: por_kam.join("<br>") } }] } if por_kam.any?
      { cardId: "resumen",
        card: { header: { title: "Reporte diario de tarifas bajas",
                          subtitle: "#{ahora.strftime('%d/%m/%Y %H:%M')} · Todos los KAM",
                          imageUrl: AVATAR, imageType: "CIRCLE" },
                sections: secciones } }
    end

    # Una línea por KAM: tarifas bajas, cuántas con servicios (llevan tarjeta) y
    # en cuántos clientes. Las más cargadas primero; pasado POR_KAM_MAX se agrupa
    # el resto para que la tarjeta no crezca sin límite.
    def resumen_por_kam(bajas)
      filas = bajas.group_by { |r| kam(r) }
                   .map { |nombre, rs| [nombre, rs.size, rs.count { |r| r[:n_servicios] > 0 }, rs.map { |r| r[:id_company] }.uniq.size] }
                   .sort_by { |nombre, n, _, _| [-n, nombre] }
      lineas = filas.first(POR_KAM_MAX).map do |nombre, n, con_uso, clientes|
        "<b>#{nombre}</b> — #{n} tarifa#{'s' if n != 1} · #{con_uso} con servicios · #{clientes} cliente#{'s' if clientes != 1}"
      end
      resto = filas.drop(POR_KAM_MAX)
      lineas << "… y #{resto.size} KAM más (#{resto.sum { |_, n, _, _| n }} tarifas)" if resto.any?
      lineas
    end

    # "Distancia Express Moto Bogota"
    def tipo(r, express)
      entrega = case express[r[:tarifa_id]]
                when "true"  then "Express"
                when "false" then "Next Day"
                end
      [MODALIDAD[r[:modalidad]] || r[:modalidad], entrega,
       VEHICULO[r[:tipo_vh]] || r[:tipo_servicio], r[:ciudad_label]].compact.join(" ")
    end

    def campo(etiqueta, valor)
      { decoratedText: { topLabel: etiqueta, text: valor.to_s } }
    end

    def boton(texto, url)
      { text: texto, onClick: { openLink: { url: url } } }
    end

    def pesos(v)
      "$ #{v.to_f.round.to_s.reverse.scan(/\d{1,3}/).join('.').reverse}"
    end

    # ── Envío ────────────────────────────────────────────────────────────────
    def webhook
      ENV[ENV_WEBHOOK].to_s
    end

    # Google Chat acepta ~1 mensaje por segundo por espacio: se espera entre
    # envíos. Con `hilo`, todos los mensajes del día van al mismo hilo.
    def publicar(cuerpo, hilo: nil)
      uri = URI(webhook)
      if hilo
        uri.query = [uri.query, "messageReplyOption=REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD"].compact.join("&")
        cuerpo = cuerpo.merge(thread: { threadKey: hilo })
      end
      req = Net::HTTP::Post.new(uri, "Content-Type" => "application/json; charset=UTF-8")
      req.body = cuerpo.to_json
      resp = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 15) do |http|
        http.request(req)
      end
      sleep 1.1
      return if resp.is_a?(Net::HTTPSuccess)

      # Nunca loguear la URL: lleva el token del webhook.
      raise "Google Chat respondió #{resp.code}: #{resp.body.to_s[0, 300]}"
    end
  end
end
