# app/services/consolidado_cash_out_service.rb
#
# v3.3.142 — El consolidado del ORIGEN DEL DINERO que los usuarios retiran de la
# Picash, agrupado por jornada de la bolsa. Es lo que muestra el submódulo
# "Consolidado - Cash Out"; vive acá y no en su controller porque ahora tiene DOS
# consumidores:
#
#   · Api::ConsolidadoCashOutController — el submódulo y su Excel de 6 hojas.
#   · InformeCashOutService — la hoja "Origen del Dinero" del informe de la
#     revisión Cash Out (el DAVIPLATA que se manda a gerencia).
#
# Si la clasificación o las pivots vivieran dos veces, el informe y el submódulo
# terminarían dando cifras distintas del mismo día y no habría forma de saber
# cuál de las dos mirar. La query (Q_CONSOLIDADO_CASH_OUT) ya era una sola; lo
# que faltaba era compartir el procesamiento.
class ConsolidadoCashOutService
  # Las dos jornadas de la bolsa. El nombre sale de la query, que clasifica por
  # la hora del movimiento: 08:01–12:00 → "Bolsa Tarde"; 12:01–08:00 (cruzando
  # la medianoche) → "Bolsa Mañana".
  JORNADAS      = ["Bolsa Mañana", "Bolsa Tarde"].freeze
  TIPOS_USUARIO = %w[Piloto Pasajero Empleado].freeze

  TIMEOUT_DEFAULT = 300

  class << self
    # Filas crudas: una por transacción (el dedup lo garantiza la query).
    def cargar(desde:, hasta:, timeout: TIMEOUT_DEFAULT)
      sql = QueriesService.format(QueriesService::Q_CONSOLIDADO_CASH_OUT,
                                  fecha_desde: desde, fecha_hasta: hasta)
      t0   = Time.now
      rows = ClickhouseClient.query(sql, timeout: timeout)
      Rails.logger.info("[ConsolidadoCashOut] Q OK: #{rows.size} filas en #{(Time.now - t0).round(1)}s (#{desde} → #{hasta})")
      rows
    end

    # Las 5 tablas resumen + los 2 detalles del submódulo.
    #
    # Reglas de no-duplicación en GRAN TOTAL:
    #   · Clientes = registros con Es_Cliente=1 (company_id NOT NULL)
    #   · Pilotos / Pasajeros / Empleados = Es_Cliente=0 + Tipo_de_Usuario
    #   · GRAN_TOTAL = Pilotos + Pasajeros + Empleados + Clientes (= SUM(todo))
    def procesar(rows, desde, hasta)
      no_cliente = rows.reject { |r| r["Es_Cliente"].to_i == 1 }
      clientes   = rows.select { |r| r["Es_Cliente"].to_i == 1 }

      {
        desde: desde, hasta: hasta, total_rows: rows.size,

        # Tabla 1: pivot Tipo × Jornada (todos los registros)
        resumen_tipo:       pivot_table(rows, key: "Tipo"),
        # Tabla 1b: pivot Tipo × DÍA. Ver pivot_por_dia — puede ser nil.
        resumen_tipo_dia:   pivot_por_dia(rows),
        # Tabla 2: pivot Tipo_de_Desglosado × Jornada
        resumen_desglosado: pivot_table(rows, key: "Tipo_de_Desglosado"),
        # Tabla 3: pivot Cliente_Nombre × Jornada (solo clientes)
        #
        # ⚠️ En la práctica esta tabla y el total de clientes vienen casi siempre
        # en CERO, y no es un bug: el WHERE de la query excluye todos los _type de
        # compañía (bookingcompanycharge, companyivacharge, commissioncompany-
        # payment, bookingcompanycollectionfee, companyinvoiceadjustment) y además
        # filtra 'Pago contraentrega Pibox'. Lo que sobrevive a la clasificación
        # —Pibox Moto, Rent, Mensajería Pibox, Motor de Retención, Bono Pibox,
        # Pago de Campaña, Inmovilizaciones, SAC Reclamaciones— son conceptos de
        # piloto, pasajero o empleado, no de comercio.
        #
        # MEDIDO el 2026-08-18 sobre las dos ventanas de bolsa del lunes 17
        # (4.396 movimientos entre las dos): CERO con Es_Cliente = 1.
        #
        # Se deja igual porque un movimiento de comercio sí puede colarse (una
        # reclamación de SAC o un pago de campaña a una cuenta con company_id) y
        # ese caso hay que verlo. Pero si alguien abre el informe y ve CLIENTES en
        # $0, la respuesta es ésta y no que se rompió el módulo.
        resumen_clientes:   pivot_table(clientes, key: "Cliente_Nombre"),
        # Tabla 4: pivot Tipo_de_Usuario × Jornada (solo NO-clientes)
        resumen_bolsa:      pivot_table(no_cliente, key: "Tipo_de_Usuario"),

        # Tabla 5: totales (sin overlap). Enteros: COP no maneja centavos y el
        # informe se lee/exporta en pesos redondos.
        totales: {
          pilotos:    no_cliente.select { |r| r["Tipo_de_Usuario"] == "Piloto"    }.sum { |r| r["Valor"].to_f }.round,
          pasajeros:  no_cliente.select { |r| r["Tipo_de_Usuario"] == "Pasajero"  }.sum { |r| r["Valor"].to_f }.round,
          empleados:  no_cliente.select { |r| r["Tipo_de_Usuario"] == "Empleado"  }.sum { |r| r["Valor"].to_f }.round,
          clientes:   clientes.sum { |r| r["Valor"].to_f }.round,
          gran_total: rows.sum { |r| r["Valor"].to_f }.round,
        },

        # Detallado para Panel 2 (Pilotos / Pasajeros / Empleados)
        # ID_Usuario = id del piloto (Pibox/Rent) o del pasajero, para poder
        # rastrear un movimiento hasta la persona sin salir del informe. Va solo
        # en este detalle: en clientes_detalle la fila es de una empresa
        # (company_id), no de una persona, y la columna quedaría vacía.
        #
        # v3.3.144: + ID_Transaccion. La query ya lo devolvía (v3.3.143) pero el
        # slice lo dejaba afuera, y sin él el detallado no tiene cómo mostrar que
        # dos filas parecidas son movimientos DISTINTOS. Pasa de verdad: en la
        # ventana 21→24/08/2026 hay 53 pares (piloto, monto) repetidos — 142
        # transacciones, todas con _id propio y ninguna reversada — que ordenadas
        # por ID de piloto quedan pegadas y se leen como una fila duplicada.
        detallado: no_cliente.map { |r| r.slice("Fecha", "Jornada", "Tipo_de_Usuario", "ID_Usuario", "Tipo", "Tipo_de_Desglosado", "Campana", "Valor", "ID_Transaccion") },

        # Detalle clientes para Panel 3
        clientes_detalle: clientes.map { |r| r.slice("Fecha", "Jornada", "Cliente_Nombre", "Tipo", "Tipo_de_Desglosado", "Campana", "Valor", "ID_Transaccion") },
      }
    end

    # Pivot Tipo × DÍA: una columna por fecha del rango cargado.
    #
    # v3.3.144. El consolidado no tenía NINGUNA dimensión de fecha: sus cuatro
    # pivots son todas "× Jornada", así que un rango de varios días se aplastaba
    # en dos columnas y no había forma de ver qué pasó cada día sin bajar al
    # detallado o exportar el Excel.
    #
    # El caso que lo destapó (ventana 21→24/08/2026, medido contra ClickHouse el
    # 2026-08-24): "Pago de Campaña" mostraba Bolsa Mañana $0 y Bolsa Tarde
    # $8.316.000, y ese $0 se lee como un error del módulo. No lo es: el lote de
    # campañas corre todos los días entre las 08:23 y las 08:35, y la regla de
    # jornada manda 08:01–12:00 a "Bolsa Tarde", así que el 100% cae ahí. Lo que
    # de verdad faltaba era el reparto por día —22/08 $4.640.000 · 23/08
    # $2.562.000 · 24/08 $1.114.000 · 21/08 nada—, que es lo que se concilia.
    #
    # La fecha sale de `Fecha`, que la query ya entrega formateada en horario de
    # Bogotá ('%d/%m/%Y %H:%i:%S'): los primeros 10 caracteres son el día. Se
    # ordena cronológicamente convirtiendo a YYYY-MM-DD, porque dd/mm/YYYY
    # ordenado como texto pone 01/09 antes que 02/08.
    #
    # Devuelve nil si el rango supera MAX_DIAS_PIVOT: con una columna por día,
    # un rango de meses da una tabla ilegible y un Excel absurdo. 62 días deja
    # pasar cualquier informe mensual, que es el uso real del submódulo.
    MAX_DIAS_PIVOT = 62

    def pivot_por_dia(rows)
      dias = rows.map { |r| r["Fecha"].to_s[0, 10] }.reject(&:empty?).uniq
      return nil if dias.empty? || dias.size > MAX_DIAS_PIVOT

      dias = dias.sort_by { |d| d.split("/").reverse.join("-") }
      con_dia = rows.map { |r| { "Tipo" => r["Tipo"], "Dia" => r["Fecha"].to_s[0, 10], "Valor" => r["Valor"] } }
      pivot_table(con_dia, key: "Tipo", jornadas: dias, col_key: "Dia")
    end

    # Pivot "key × columnas" con Total por fila + fila TOTAL final.
    # Los importes salen en pesos ENTEROS: se redondea una sola vez, al final de
    # cada suma, para que las filas sigan cuadrando contra el total.
    #
    # `jornadas` es parametrizable porque el informe de la revisión Cash Out no
    # usa las dos jornadas fijas: sus columnas son las ventanas que se están
    # revisando (puede ser una sola, o un rango custom). Ver
    # InformeCashOutService#consolidado_origen.
    #
    # v3.3.144: `col_key` dice de qué campo de la fila sale la columna. Sigue
    # siendo "Jornada" por defecto (el informe depende de eso), pero permite
    # pivotear por día sin duplicar este método — ver resumen_tipo_dia.
    def pivot_table(rows, key:, jornadas: JORNADAS, col_key: "Jornada")
      agg = Hash.new { |h, k| h[k] = Hash.new(0.0) }
      rows.each do |r|
        label   = (r[key].to_s.empty? ? "(sin valor)" : r[key].to_s)
        jornada = r[col_key].to_s
        agg[label][jornada] += r["Valor"].to_f
      end
      out_rows = agg.sort_by { |label, _| -agg[label].values.sum }.map do |label, js|
        row = { "label" => label }
        jornadas.each { |j| row[j] = (js[j] || 0.0).round }
        row["Total"] = jornadas.sum { |j| row[j] }
        row
      end
      totals = { "label" => "TOTAL" }
      jornadas.each { |j| totals[j] = out_rows.sum { |r| r[j].to_i } }
      totals["Total"] = out_rows.sum { |r| r["Total"].to_i }
      { rows: out_rows, totals: totals, jornadas: jornadas }
    end
  end
end
