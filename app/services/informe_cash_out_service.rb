# app/services/informe_cash_out_service.rb
# Informe Cash Out — arma el libro de Excel que se envía a gerencia, con los
# retiros de la(s) jornada(s) que se esté revisando en el tablero.
#
# Reglas del informe (las mismas que se hacían a mano):
#   · Drivers   = retiros de pilotos, pasajeros y empleados.
#   · Comercios = retiros con company_id (clientes B2B).
#   · TOTAL     = retiros de drivers de la jornada.
#   · EMPLEADOS = lo retirado por cuentas de nómina.
#   · RENT / RECARGA / ENVIO / INMOVILIZACIONES = de dónde entró la plata que
#     retiraron esos usuarios (query Origen de Dinero, agrupado por su columna
#     Categoria), dentro de la ventana de la jornada.
#   · CAMPAÑAS = igual, pero desde el ANCLA de cada cuenta (su último cash out,
#     tope 30 días) y no desde el inicio de la jornada — v3.3.146, misma ventana
#     que la alerta 'RevisarPagoCampañas' del tablero. Con la ventana de la
#     jornada daba $0 siempre en la Bolsa Mañana. Ver campanas_desde_ancla.
#   · PIBOX     = TOTAL − EMPLEADOS − (las demás categorías). Absorbe la
#     diferencia para que las categorías sumen exacto el total.
#
# v3.3.142: el libro trae además la hoja "Origen del Dinero" — el consolidado
# del submódulo "Consolidado - Cash Out", con una columna por jornada revisada —
# y desde v3.3.143 la hoja "Detalle Origen", que es ese mismo consolidado
# movimiento a movimiento (id de la transacción, fecha, jornada, contraparte,
# tipo y valor). Las dos hojas salen de la MISMA consulta: la de resumen es la
# que se lee y la de detalle es la que se filtra para rastrear una cifra.
# Ojo que NO es lo mismo que las categorías del tablero TD: esas miran el origen
# del dinero SOLO de los usuarios que retiraron en la jornada y lo resumen en 6
# columnas; el consolidado mira TODO lo que entró a la Picash en la ventana, con
# la clasificación completa (Tipo y Tipo Desglosado). Conviven a propósito: TD es
# el informe que se firma y el consolidado es contra lo que se cuadra.
#
# Histórico: si se pide la bolsa de la TARDE, el libro trae también la bolsa de
# la MAÑANA de ese mismo día, para que quede el día completo en un solo archivo.
#
# Un rango custom se dibuja como una sola sección (en el bloque de la mañana).
#
# v3.3.174: hoja "RECHAZOS" al final — retiros rechazados DENTRO de la ventana
# de cada jornada, con su reembolso. Ver rechazos_de.
class InformeCashOutService
  # Orden de las columnas en la tabla de cada bolsa.
  CATEGORIAS_TD = %w[PIBOX RENT RECARGA ENVIO INMOVILIZACIONES CAMPAÑAS].freeze

  # Categoria que devuelve la query (normalizada) → columna del informe.
  MAPA_CATEGORIA = {
    "pibox"            => "PIBOX",
    "rent"             => "RENT",
    "recarga"          => "RECARGA",
    "envio"            => "ENVIO",
    "inmovilizaciones" => "INMOVILIZACIONES",
    "pagodecampanas"   => "CAMPAÑAS",
  }.freeze

  # Categorías que NO se suman desde Q_INFORME_CASH_OUT_ORIGEN, cada una por su
  # motivo (ver categorias_origen):
  #   · PIBOX    — es el ajuste, se calcula por diferencia contra el total.
  #   · CAMPAÑAS — sale de Q_INFORME_CASH_OUT_CAMPANAS, que mira desde el ancla
  #                y no desde el inicio de la jornada. Si además se sumara acá,
  #                en la Bolsa Tarde (cuya ventana SÍ contiene el lote de las
  #                08:2x) cada pago se contaría dos veces.
  CATEGORIAS_FUERA_DE_ORIGEN = %w[PIBOX CAMPAÑAS].freeze

  TIMEOUT_RETIROS  = 300
  TIMEOUT_ORIGEN   = 300
  # v3.3.146: la de campañas mira 30 días hacia atrás para calcular el ancla,
  # pero sólo sobre las cuentas que retiraron y sólo un _type, así que es la más
  # liviana de las tres. Mismo techo por consistencia.
  TIMEOUT_CAMPANAS = 300
  # Una por jornada revisada. La ventana es de horas (no de días como en el
  # submódulo), así que sobra, pero un lunes la de la mañana abarca el fin de
  # semana entero y ahí sí hay volumen.
  #
  # Medido el 2026-08-18 sobre las dos ventanas del lunes 17: 7,1s la de la
  # mañana (3 días) y 18,7s la de la tarde (4 horas). El orden no es un error de
  # tipeo — el tiempo lo manda la carga del cluster, no el tamaño de la ventana.
  #
  # ⚠️ Las dos van SECUENCIALES, una por request de ClickHouse, y así tiene que
  # quedar: juntarlas en un UNION ALL para "ahorrar un viaje" hace que CH
  # materialice las dos a la vez (con sus cinco FINAL) y pida ~165 GiB. Probado
  # el 2026-08-18: MEMORY_LIMIT_EXCEEDED y el OvercommitTracker mató la query.
  TIMEOUT_CONSOLIDADO = 300

  # Tope de ids que se inyectan en la query de origen de dinero. Una jornada
  # grande ronda los 500-600 usuarios; el tope es una malla de seguridad para
  # que un rango custom enorme no arme un SQL de megabytes.
  MAX_IDS_ORIGEN = 5_000

  # v3.3.174: hoja RECHAZOS. El retiro puede ser bastante anterior a su rechazo
  # (ver rechazos_de), por eso el scan de retiros mira 60 días hacia atrás;
  # medido: ~1 s por jornada.
  RECHAZOS_LOOKBACK_DIAS = 60
  TIMEOUT_RECHAZOS       = 120

  class << self
    # bolsa: "manana" | "tarde" | "custom"
    # desde/hasta: 'YYYY-MM-DD HH:MM:SS' (ventana ya resuelta por el controller)
    def generar(bolsa:, desde:, hasta:)
      secciones  = ventanas(bolsa, desde, hasta).map { |v| construir_seccion(v) }
      fecha      = fecha_de(hasta)
      consolidado = consolidado_origen(secciones)
      bytes      = InformeCashOutExcelBuilder.build(fecha: fecha, secciones: secciones,
                                                   consolidado: consolidado)

      {
        bytes:     bytes,
        filename:  nombre_archivo(fecha, bolsa),
        resumen:   secciones.map { |s|
          { jornada: s[:jornada], desde: s[:desde], hasta: s[:hasta],
            retiros: s[:drivers].size, comercios: s[:comercios].size,
            total: s[:total], pibox: s[:pibox], empleados: s[:empleados],
            categorias: s[:categorias], otros: s[:otros],
            rechazos: s[:rechazos]&.size }
        },
        # Para que el tablero pueda mostrar de una si la hoja nueva trajo datos.
        consolidado: { movimientos: consolidado[:total_rows],
                       gran_total:  consolidado[:totales][:gran_total],
                       detalle:     consolidado[:detalle].size },
      }
    end

    # ── Ventanas ─────────────────────────────────────────────────────────
    # Para la tarde se agrega la mañana del mismo día (histórico del día).
    def ventanas(bolsa, desde, hasta)
      case bolsa
      when "tarde"
        dia = fecha_de(hasta)
        [
          { jornada: "manana", titulo: "BOLSA MAÑANA", **ventana_manana(dia) },
          { jornada: "tarde",  titulo: "BOLSA TARDE",  desde: desde, hasta: hasta },
        ]
      when "manana"
        [{ jornada: "manana", titulo: "BOLSA MAÑANA", desde: desde, hasta: hasta }]
      else
        [{ jornada: "custom", titulo: "RANGO REVISADO", desde: desde, hasta: hasta }]
      end
    end

    # Mañana = 12:00:01 del último día hábil anterior → 08:00 del día.
    # El :00:01 (y no :01:00) es a propósito: ver ventana_jornada en
    # CashOutController — con :01:00 quedaba un hueco de 59s entre bolsas.
    def ventana_manana(dia)
      { desde: "#{ultimo_dia_habil(dia)} 12:00:01", hasta: "#{dia} 08:00:00" }
    end

    def ultimo_dia_habil(dia)
      d = dia - 1
      d -= 1 while d.saturday? || d.sunday? || FestivosColombia.festivo?(d)
      d
    end

    private

    def construir_seccion(ventana)
      filas = ClickhouseClient.query(
        QueriesService.format(QueriesService::Q_INFORME_CASH_OUT_RETIROS,
                              desde: ventana[:desde], hasta: ventana[:hasta]),
        timeout: TIMEOUT_RETIROS,
      )

      drivers, comercios = partir(filas)
      total     = drivers.sum { |d| d[:valor] }.round
      empleados = drivers.select { |d| d[:tipo_usuario] == "Empleado" }.sum { |d| d[:valor] }.round
      total_comercios = comercios.sum { |c| c[:valor] }.round

      categorias, otros, campanas = categorias_origen(ventana, drivers)
      pibox = (total - empleados - categorias.values.sum).round

      ventana.merge(
        drivers:         drivers,
        comercios:       comercios,
        total:           total,
        total_comercios: total_comercios,
        empleados:       empleados,
        categorias:      categorias,
        otros:           otros,
        pibox:           pibox,
        # v3.3.147: los movimientos de campaña detrás de la columna CAMPAÑAS,
        # para el bloque de la hoja "Origen del Dinero".
        campanas:        campanas,
        # v3.3.174: hoja RECHAZOS. nil = no se pudo consultar (la hoja lo dice).
        rechazos:        rechazos_de(ventana),
      )
    end

    # v3.3.174 — Rechazos OCURRIDOS dentro de la ventana de la jornada (plata
    # que volvió al Picash en esa jornada), sin importar cuándo se pidió el
    # retiro. Decisión de Monitoreo (30/09/2026): Trump rechaza hacia las 15:30,
    # así que los rechazos de un día caen en la Bolsa Mañana del día hábil
    # siguiente; filtrar por fecha del retiro dejaba la hoja casi siempre vacía
    # al generar el informe a primera hora.
    #
    # La fecha de rechazo es la misma que muestra el modal "Rechazos" del
    # tablero (ver Q_CASH_OUT_RECHAZOS). El retiro puede ser bastante anterior
    # al rechazo, por eso el scan de retiros mira 60 días hacia atrás.
    #
    # Hoja auxiliar: si la consulta falla, el informe sale igual y la hoja lo
    # avisa, en vez de quedarse sin el libro que se envía a gerencia.
    def rechazos_de(ventana)
      desde, hasta = ventana[:desde], ventana[:hasta]
      filtro = "AND created_at BETWEEN toDateTime('#{desde}','America/Bogota') - INTERVAL #{RECHAZOS_LOOKBACK_DIAS} DAY " \
               "AND toDateTime('#{hasta}','America/Bogota')"
      filtro_final = "AND #{QueriesService::RECHAZO_FECHA_SQL} " \
                     "BETWEEN toDateTime('#{desde}','America/Bogota') AND toDateTime('#{hasta}','America/Bogota')"
      sql = QueriesService.format(QueriesService::Q_CASH_OUT_RECHAZOS, filtro: filtro, filtro_final: filtro_final)
      ClickhouseClient.query(sql, timeout: TIMEOUT_RECHAZOS).map do |r|
        {
          id_tx:           r["id_tx"].to_s,
          consecutivo:     r["consecutivo"].to_s,
          fecha_retiro:    r["fecha_retiro"].to_s,
          fecha_rechazo:   r["fecha_rechazo"].to_s,
          fecha_reembolso: r["fecha_reembolso"].to_s,
          tipo:            r["tipo"].to_s,
          nombre:          r["nombre"].to_s,
          valor:           r["valor_tx"].to_f.round,
          motivo:          r["motivo"].to_s,
        }
      end.sort_by { |f| f[:fecha_rechazo] }
    rescue => e
      Rails.logger.error("[InformeCashOut rechazos] #{e.class}: #{e.message}")
      nil
    end

    # Una fila por retiro. Con company_id → Comercios; si no → Drivers.
    def partir(filas)
      drivers   = []
      comercios = []
      filas.each do |f|
        id_company = f["id_company"].to_s.strip
        valor      = f["valor"].to_f.abs
        if id_company.empty?
          drivers << {
            nombre:       f["name_user"].to_s,
            valor:        valor,
            consecutivo:  f["consecutivo"].to_s,
            id_passenger: f["id_passenger"].to_s,
            score:        f["max_score"],
            key:          f["tipo_de_usuario"].to_s,
            tipo_usuario: f["type_service"].to_s,
          }
        else
          comercios << {
            nombre:      f["name_company"].to_s,
            valor:       valor,
            consecutivo: f["consecutivo"].to_s,
            id_company:  id_company,
          }
        end
      end
      [ordenar(drivers), ordenar(comercios)]
    end

    def ordenar(filas)
      filas.sort_by { |f| f[:consecutivo].to_i }
    end

    # De dónde entró la plata de los usuarios que retiraron (sin empleados).
    def categorias_origen(ventana, drivers)
      ids = ids_origen(drivers)
      return [{}, 0.0, []] if ids.empty?

      categorias, otros = origen_en_ventana(ventana, ids)

      # v3.3.146: CAMPAÑAS aparte, desde el ancla y no desde el inicio de la
      # jornada. Ver campanas_desde_ancla.
      # v3.3.147: se devuelven además los movimientos, que es lo que la hoja
      # "Origen del Dinero" desglosa por campaña, por día y por piloto.
      campanas = campanas_desde_ancla(ventana, ids)
      total    = campanas.sum { |f| f[:valor] }
      categorias["CAMPAÑAS"] = total if total.positive?

      [categorias.transform_values { |v| v.round }, otros.round, campanas]
    end

    # Los ids de piloto/pasajero que retiraron, sin empleados (EMPLEADOS es su
    # propia columna del informe). Son ObjectId de Mongo: sólo hex. Filtrar
    # cualquier otra cosa deja la interpolación a prueba de inyección.
    def ids_origen(drivers)
      drivers.reject { |d| d[:tipo_usuario] == "Empleado" }
             .map { |d| d[:id_passenger] }
             .reject(&:empty?)
             .uniq
             .first(MAX_IDS_ORIGEN)
             .grep(/\A[a-f0-9]{24}\z/i)
    end

    # Categorías que salen de la ventana de la jornada (todas menos CAMPAÑAS).
    def origen_en_ventana(ventana, ids)
      sql = QueriesService.format(
        QueriesService::Q_INFORME_CASH_OUT_ORIGEN,
        desde: ventana[:desde], hasta: ventana[:hasta],
        ids: ids.map { |i| "'#{i}'" }.join(","),
      )
      filas = ClickhouseClient.query(sql, timeout: TIMEOUT_ORIGEN)

      categorias = Hash.new(0.0)
      otros      = 0.0
      filas.each do |f|
        etiqueta = MAPA_CATEGORIA[normalizar(f["Categoria"])]
        valor    = f["valor"].to_f.abs
        if etiqueta.nil?
          otros += valor
        elsif !CATEGORIAS_FUERA_DE_ORIGEN.include?(etiqueta)
          categorias[etiqueta] += valor
        end
      end
      [categorias, otros]
    end

    # v3.3.146 — Pagos de campaña de esos mismos usuarios, contados DESDE EL
    # ANCLA de cada cuenta (su último cash out, tope 30 días).
    #
    # Es la ventana de la regla 'RevisarPagoCampañas' del tablero, y va acá por
    # el mismo motivo que allá: el lote de campañas corre entre las 08:2x y las
    # 08:4x, y la ventana de la Bolsa Mañana (12:01 → 08:00) cae justo ENTRE dos
    # lotes, así que no ve ninguno. Con la ventana de la jornada, CAMPAÑAS daba
    # $0 en la mañana y el Excel ni siquiera dibujaba la columna, mientras el
    # tablero del mismo rango marcaba 21 retiros "con pago de campañas".
    # Medido sobre 2026-08-26 12:01:00 → 2026-08-27 08:00:00: $0 en ventana,
    # $1.388.000 (20 cuentas, 123 movimientos) desde el ancla.
    #
    # ⚠️ Ojo con lo que la cifra significa: es la plata de campañas que esos
    # usuarios recibieron desde su último retiro, no una porción del retiro de
    # la jornada. Puede ser mayor que lo que un piloto retiró hoy si dejó saldo
    # en la billetera. Como PIBOX se calcula por diferencia, todo lo que suba
    # CAMPAÑAS baja PIBOX. En la ventana medida son $1.388.000 sobre
    # $31.587.482 (4,4%), pero conviene tenerlo presente al conciliar.
    #
    # Un fallo acá NO puede tumbar el informe: la hoja TD se sigue pudiendo
    # armar sin la columna, que es exactamente como salía hasta v3.3.145.
    def campanas_desde_ancla(ventana, ids)
      sql = QueriesService.format(
        QueriesService::Q_INFORME_CASH_OUT_CAMPANAS,
        desde: ventana[:desde], hasta: ventana[:hasta],
        ids: ids.map { |i| "'#{i}'" }.join(","),
      )
      filas = ClickhouseClient.query(sql, timeout: TIMEOUT_CAMPANAS).map do |f|
        { id_piloto: f["id_passenger"].to_s,
          fecha:     f["fecha"].to_s,
          campana:   f["campana"].to_s,
          valor:     f["valor"].to_f }
      end
      total = filas.sum { |f| f[:valor] }
      Rails.logger.info(
        "[InformeCashOut] campañas desde ancla: #{filas.size} movimientos · " \
        "#{filas.map { |f| f[:id_piloto] }.uniq.size} pilotos · $#{total.round} " \
        "(#{ventana[:desde]} → #{ventana[:hasta]})",
      )
      filas
    rescue StandardError => e
      Rails.logger.error("[InformeCashOut] campañas desde ancla FALLÓ: #{e.class}: #{e.message}")
      []
    end

    def normalizar(texto)
      texto.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, "").downcase.gsub(/[^a-z0-9]/, "")
    end

    # ── Consolidado del origen del dinero (hoja "Origen del Dinero") ─────
    #
    # Es el MISMO consolidado del submódulo "Consolidado - Cash Out": la query y
    # el procesamiento salen de ConsolidadoCashOutService, así que el informe no
    # puede quedar diciendo una cifra distinta de la que muestra el portal.
    #
    # Dos diferencias con el submódulo, las dos a propósito:
    #
    # 1. Las columnas son las jornadas que ESTE informe está revisando, no las
    #    dos fijas. Si se revisó solo la mañana, hay una sola columna.
    #
    # 2. La jornada de cada movimiento la decide la VENTANA en la que cayó, no la
    #    hora del movimiento. El submódulo clasifica por hora (08:01–12:00 →
    #    Tarde, resto → Mañana), y para un día hábil normal da igual. Pero la
    #    ventana de la mañana arranca al mediodía del último día HÁBIL: un lunes
    #    abarca todo el fin de semana, y un movimiento del sábado 10:00 quedaría
    #    marcado "Bolsa Tarde" por la hora cuando en realidad se paga en la bolsa
    #    del lunes por la mañana. Acá se corre una query por ventana y se sella
    #    cada fila con la jornada de esa ventana, que es la misma atribución con
    #    la que las hojas Drivers y Comercios del informe cuentan los retiros.
    #    Es la razón por la que este informe puede diferir del submódulo un lunes
    #    o un día después de festivo.
    #
    #    MEDIDO contra producción, lunes 2026-08-17 (bolsa tarde ⇒ dos ventanas):
    #
    #      Ventana mañana (vie 14 12:00:01 → lun 17 08:00:00)
    #        4.213 movimientos · $110.965.083
    #        de los cuales, por la regla HORARIA: 3.421 mov / $100.641.932 serían
    #        "Bolsa Mañana" y 792 mov / $10.323.151 (9,3%) "Bolsa Tarde"
    #      Ventana tarde  (lun 17 08:00:01 → lun 17 12:00:00)
    #        183 movimientos · $2.133.865
    #
    #    O sea: esos $10,3M del sábado y domingo entre 08:01 y 12:00 se pagan en
    #    la bolsa del LUNES POR LA MAÑANA. Con la regla horaria se habrían ido a
    #    la columna "Bolsa Tarde", mezclados con los $2,1M de la tarde real —
    #    9,3% de la bolsa en la columna equivocada. No es un caso de borde
    #    teórico: pasa todos los lunes.
    #
    #    Cifras esperadas de la hoja para ese día (columna → total):
    #      BOLSA MAÑANA $110.965.083 · BOLSA TARDE $2.133.865 · GRAN TOTAL $113.098.948
    #      Por Tipo, en la mañana: Mensajería Pibox $100.417.812 ·
    #      Pago de Campaña $8.836.000 · Rent $1.640.379 ·
    #      Pago Reclamaciones $69.800 · Motor de Retención $1.092
    def consolidado_origen(secciones)
      etiquetas = secciones.map { |s| s[:titulo] }
      filas = secciones.flat_map do |s|
        ConsolidadoCashOutService
          .cargar(desde: s[:desde], hasta: s[:hasta], timeout: TIMEOUT_CONSOLIDADO)
          .map { |r| r.merge("Jornada" => s[:titulo]) }
      end

      no_cliente = filas.reject { |r| r["Es_Cliente"].to_i == 1 }
      clientes   = filas.select { |r| r["Es_Cliente"].to_i == 1 }
      pivot = ->(rows, key) { ConsolidadoCashOutService.pivot_table(rows, key: key, jornadas: etiquetas) }

      {
        jornadas:   etiquetas,
        total_rows: filas.size,
        tipo:       pivot.(filas,      "Tipo"),
        desglosado: pivot.(filas,      "Tipo_de_Desglosado"),
        usuario:    pivot.(no_cliente, "Tipo_de_Usuario"),
        clientes:   pivot.(clientes,   "Cliente_Nombre"),
        # v3.3.143: el movimiento a movimiento detrás de esas pivots, para la
        # hoja "Detalle Origen". Va en UNA sola tabla (y no partido en drivers /
        # comercios como el submódulo) porque acá sirve para rastrear: se filtra
        # por la columna que haga falta y los totales tienen que cuadrar con la
        # hoja de resumen sin sumar dos tablas.
        detalle: filas.map { |r| fila_detalle(r) },
        # v3.3.147: los pagos de campaña de quienes retiraron, en su propio
        # bloque. Ver resumen_campanas.
        campanas: resumen_campanas(secciones),
        totales: {
          pilotos:    no_cliente.select { |r| r["Tipo_de_Usuario"] == "Piloto"   }.sum { |r| r["Valor"].to_f }.round,
          pasajeros:  no_cliente.select { |r| r["Tipo_de_Usuario"] == "Pasajero" }.sum { |r| r["Valor"].to_f }.round,
          empleados:  no_cliente.select { |r| r["Tipo_de_Usuario"] == "Empleado" }.sum { |r| r["Valor"].to_f }.round,
          clientes:   clientes.sum { |r| r["Valor"].to_f }.round,
          gran_total: filas.sum { |r| r["Valor"].to_f }.round,
        },
      }
    end

    # v3.3.147 — Los pagos de campaña de los usuarios que retiraron, para el
    # bloque propio de la hoja "Origen del Dinero".
    #
    # ⚠️ Va en un bloque APARTE y NO sumado a las cuatro pivots de esa hoja, a
    # propósito. Las pivots son de la VENTANA revisada y tienen que seguir
    # cuadrando contra el submódulo «Consolidado - Cash Out» — el encabezado de
    # la hoja promete justamente eso ("es el mismo consolidado…, con N
    # movimientos en la(s) ventana(s) revisada(s)"). Estos pagos son de OTRA
    # ventana: desde el último retiro de cada usuario, tope 30 días, la misma de
    # la alerta del tablero. Mezclarlos rompería la conciliación y dejaría dos
    # cifras distintas del mismo día sin forma de saber cuál mirar.
    #
    # Se pidió que la hoja los muestre igual (Monitoreo, 27/08/2026): revisando
    # la Bolsa Mañana el tablero marcaba retiros con pago de campañas y la hoja
    # no traía ni una fila, y esa contradicción es la que hay que resolver. La
    # respuesta es mostrarlos rotulados, no fundirlos en el total.
    #
    # Devuelve nil si no hubo ninguno, para que el bloque no se dibuje.
    def resumen_campanas(secciones)
      filas = secciones.flat_map { |s| s[:campanas] || [] }
      return nil if filas.empty?

      {
        total:       filas.sum { |f| f[:valor] }.round,
        pilotos:     filas.map { |f| f[:id_piloto] }.uniq.size,
        movimientos: filas.size,
        por_campana: agrupar_campanas(filas) { |f| f[:campana].to_s.strip.empty? ? "(sin nombre)" : f[:campana] },
        # La fecha viene 'dd/mm/YYYY HH:mm:ss': los primeros 10 son el día. Se
        # ordena cronológicamente, no por monto — es una serie de tiempo.
        por_dia:     agrupar_campanas(filas) { |f| f[:fecha].to_s[0, 10] }
                       .sort_by { |r| r["label"].split("/").reverse.join("-") },
        por_piloto:  agrupar_campanas(filas) { |f| f[:id_piloto] },
      }
    end

    # Agrupa los movimientos por lo que devuelva el bloque, de mayor a menor.
    def agrupar_campanas(filas)
      filas.group_by { |f| yield(f) }
           .map { |label, fs| { "label" => label, "movimientos" => fs.size, "valor" => fs.sum { |f| f[:valor] }.round } }
           .sort_by { |r| -r["valor"] }
    end

    # Un movimiento del consolidado, aplanado para la hoja de detalle.
    #
    # Dos columnas se unifican a propósito, para que la hoja se lea de corrido:
    #
    #   · tipo_usuario — para un movimiento de comercio la query igual clasifica
    #     Piloto/Pasajero/Empleado por la cuenta, pero lo que corresponde decir es
    #     "Cliente": es la contraparte real y es como lo cuenta el resto del
    #     informe (la hoja Comercios).
    #   · id_contraparte — el passenger_id del piloto o del pasajero, o el
    #     company_id si es un comercio. Un solo campo con el identificador de
    #     quien recibió la plata.
    #
    # Va en UNA tabla y sin columna de nombre de comercio por una razón medida:
    # los movimientos de comercio prácticamente no existen en este consolidado
    # (cero en 4.396 movimientos, 2026-08-18 — el porqué está en
    # ConsolidadoCashOutService#procesar). Partirla en dos hojas dejaría una
    # permanentemente vacía, y una columna de nombre sería una columna vacía.
    def fila_detalle(r)
      cliente = r["Es_Cliente"].to_i == 1
      {
        id_tx:          r["ID_Transaccion"].to_s,
        fecha:          r["Fecha"].to_s,
        jornada:        r["Jornada"].to_s,
        tipo_usuario:   cliente ? "Cliente" : r["Tipo_de_Usuario"].to_s,
        id_contraparte: (cliente ? r["ID_Cliente"] : r["ID_Usuario"]).to_s,
        tipo:           r["Tipo"].to_s,
        desglosado:     r["Tipo_de_Desglosado"].to_s,
        valor:          r["Valor"].to_f.round,
      }
    end

    def fecha_de(hasta)
      Date.parse(hasta.to_s[0, 10])
    rescue ArgumentError
      Time.now.getlocal("-05:00").to_date
    end

    def nombre_archivo(fecha, bolsa)
      meses = %w[Enero Febrero Marzo Abril Mayo Junio Julio Agosto Septiembre Octubre Noviembre Diciembre]
      sufijo = case bolsa
               when "tarde"  then "Manana-y-Tarde"
               when "manana" then "Manana"
               else "Rango"
               end
      "DAVIPLATA-#{fecha.day}-#{meses[fecha.month - 1]}-#{fecha.year}_#{sufijo}.xlsx"
    end
  end
end
