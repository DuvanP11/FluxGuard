# app/services/rent_corporativo_service.rb
# Facturación Rent Corporativo — arma el informe que antes generaba el script
# Python (main.py + query.sql + query2.sql) y que se entregaba como
# "Facturación Rent Corporativo <Mes>.xlsx".
#
# Corre las 4 fases de QueriesService (bookings → wallet → pasajeros → cupo),
# las cruza en Ruby por id y devuelve:
#
#   filas    → una por booking, con las 30 columnas de la hoja "Data <Mes>"
#   cupo     → [{ _id, name, max_wallet_negative_dollars }] (hoja "Cupo")
#   pilotos  → pivote por piloto/booking (hoja "Data Pilotos Rent B2B")
#   resumen  → un cuadro por Payment Type ≠ Cash (hoja "Resumen")
#   kpis     → totales para las tarjetas del portal
#
# ⚠️ Cash queda FUERA del Resumen a propósito: la plantilla sólo trae los
# cuadros "Company Wallet" y "Credit Card", que es lo que se factura a la
# empresa. Los servicios Cash se pagan al piloto en mano y se reportan aparte
# en `cash` para que no desaparezcan de la vista.

class RentCorporativoService
  # Orden fijo de los cuadros del Resumen (sólo se pintan los presentes).
  ORDEN_PAYMENT_TYPE = ["Company Wallet", "Credit Card", "Voucher", "Other"].freeze

  MESES_ES = {
    1 => "Enero", 2 => "Febrero", 3 => "Marzo", 4 => "Abril",
    5 => "Mayo", 6 => "Junio", 7 => "Julio", 8 => "Agosto",
    9 => "Septiembre", 10 => "Octubre", 11 => "Noviembre", 12 => "Diciembre",
  }.freeze

  # Encabezados EXACTOS de la hoja "Data <Mes>" de la plantilla, en orden.
  HEADERS = [
    "Booking_ID", "Company ID", "Date/Time", "Scheduled Time", "Ciudad",
    "Nombre Compañia", "Usuario/Tienda", "Direccion Salida", "Direccion Entrega",
    "Distancia Recorrida", "ESTIMATED_TRAVELED_DISTANCE", "TRAVELED_DISTANCE",
    "Traveled Time", "Final Service Cost", "Valor final con Ajuste", "GMV",
    "Company", "Ganancia piloto", "Ganancia Corporativo", "Ganancia Total",
    "KAM", "Driver ID", "Nombre Driver", "Document Type", "COD Identification",
    "VAL_AMOUNT_BOOKING_DRIVER_PAYMENT", "VAL_AMOUNT_COMMISSION_COMPANY_PAYMENT",
    "VT.NAME__VA:ES::STRING", "Payment Type", "BUSINESS_TYPE",
  ].freeze

  # Claves de cada fila, en el mismo orden que HEADERS.
  KEYS = %i[
    booking_id company_id date_time scheduled_time ciudad
    nombre_compania usuario_tienda direccion_salida direccion_entrega
    distancia_recorrida estimated_traveled_distance traveled_distance
    traveled_time final_service_cost valor_final_con_ajuste gmv
    company ganancia_piloto ganancia_corporativo ganancia_total
    kam driver_id nombre_driver document_type cod_identification
    val_amount_booking_driver_payment val_amount_commission_company_payment
    vt_name_es payment_type business_type
  ].freeze

  PAYMENT_CD = { "1" => "Cash", "2" => "Voucher", "3" => "Credit Card" }.freeze

  def self.generar(filtros, ch: ClickhouseClient, logger: Rails.logger)
    new(filtros, ch: ch, logger: logger).call
  end

  def initialize(filtros, ch:, logger:)
    @f      = filtros
    @ch     = ch
    @logger = logger
  end

  def call
    t0 = Time.now
    bookings = fase_bookings
    @logger.info("[RentCorporativo] fase 1 bookings: #{bookings.size} filas en #{(Time.now - t0).round(1)}s")

    ids = bookings.map { |b| b["booking_id"].to_s }.uniq
    wat = ids.empty? ? {} : fase_wat(ids)
    @logger.info("[RentCorporativo] fase 2 wallet: #{wat.size} bookings con transacciones")

    ids_personas = bookings.flat_map { |b| [b["passenger_id"], b["driver_id"], b["kam_id"]] }
                           .map(&:to_s).reject(&:empty?).uniq
    personas = ids_personas.empty? ? {} : fase_pasajeros(ids_personas)
    @logger.info("[RentCorporativo] fase 3 pasajeros: #{personas.size} de #{ids_personas.size}")

    ids_comp = bookings.map { |b| b["company_id"].to_s }.reject(&:empty?).uniq
    cupo = ids_comp.empty? ? [] : fase_cupo(ids_comp)
    cupo_por_id = cupo.to_h { |c| [c["_id"].to_s, c["max_wallet_negative_dollars"].to_f] }
    @logger.info("[RentCorporativo] fase 4 cupo: #{cupo.size} compañías")

    filas = armar_filas(bookings, wat, personas)

    {
      desde:    @f[:desde],
      hasta:    @f[:hasta],
      filtros:  { tipo: @f[:tipo_busqueda], valor: @f[:busqueda] },
      periodo:  periodo_texto(filas),
      filas:    filas,
      cupo:     cupo.sort_by { |c| c["name"].to_s },
      pilotos:  pivote_pilotos(filas),
      resumen:  resumen_por_payment_type(filas, cupo_por_id),
      cash:     bloque_cash(filas),
      kpis:     kpis(filas),
      elapsed:  (Time.now - t0).round(1),
    }
  end

  private

  # ──────────────────────────────────────────────────────────────────────
  # Fases ClickHouse
  # ──────────────────────────────────────────────────────────────────────

  def fase_bookings
    sql = QueriesService.format(
      QueriesService::Q_RENT_CORP_BOOKINGS,
      desde:           @f[:desde],
      hasta:           @f[:hasta],
      filtro_busqueda: filtro_busqueda_sql,
    )
    @ch.query(sql, timeout: 600)
  end

  # Un booking por fila; la query ya agrupa por booking_id.
  def fase_wat(ids)
    sql = QueriesService.format(QueriesService::Q_RENT_CORP_WAT, ids: lista_sql(ids))
    @ch.query(sql, timeout: 600).to_h { |r| [r["booking_id"].to_s, r] }
  end

  def fase_pasajeros(ids)
    sql = QueriesService.format(QueriesService::Q_RENT_CORP_PASAJEROS, ids: lista_sql(ids))
    @ch.query(sql, timeout: 300).to_h { |r| [r["_id"].to_s, r] }
  end

  def fase_cupo(ids)
    sql = QueriesService.format(QueriesService::Q_RENT_CORP_CUPO, ids: lista_sql(ids))
    @ch.query(sql, timeout: 300)
  end

  # El filtro de búsqueda entra a un literal SQL: se quita todo lo que pueda
  # cerrarlo o comentar el resto (mismo criterio que Comisión Recaudo CV).
  # v3.3.171: además de quitar lo de arriba, se escapa con lit (defensa en
  # profundidad: el escape estándar del portal).
  def esc(valor)
    QueriesService.lit(valor.to_s.gsub(/['"\\;%]|--/, ""))
  end

  def lista_sql(ids)
    ids.map { |id| "'#{esc(id)}'" }.join(",")
  end

  def filtro_busqueda_sql
    v = esc(@f[:busqueda]).strip
    return "" if v.empty?
    case @f[:tipo_busqueda].to_s
    when "driver_id"  then "AND b.driver_id = '#{v}'"
    when "company_id" then "AND b.company_id = '#{v}'"
    else                   "AND comp.name ILIKE '%#{v}%'"
    end
  end

  # ──────────────────────────────────────────────────────────────────────
  # Filas: las 30 columnas, con la aritmética del SELECT original
  # ──────────────────────────────────────────────────────────────────────

  def armar_filas(bookings, wat, personas)
    vistos = {}
    filas  = []

    bookings.each do |b|
      id = b["booking_id"].to_s
      next if id.empty? || vistos[id]  # el SELECT original era DISTINCT
      vistos[id] = true

      tienda = personas[b["passenger_id"].to_s]
      piloto = personas[b["driver_id"].to_s]
      # Los dos eran INNER JOIN en el original: sin tienda o sin piloto la fila
      # no entraba al informe. Se respeta.
      next if tienda.nil? || piloto.nil?

      kam = personas[b["kam_id"].to_s]
      t   = wat[id]

      driver_pay = t && t["driver"].to_f
      comp_pay   = t && t["company"].to_f
      bdp        = t && t["booking_driver_payment"].to_f

      cfc  = num_o_nil(b["company_final_cost"])
      fc   = num_o_nil(b["final_cost"])
      acfc = num_o_nil(b["additional_company_final_cost"])
      dcfc = num_o_nil(b["dispute_company_final_cost"])
      tcfc = num_o_nil(b["total_company_final_cost"])

      # GMV = ifNull(company_final_cost, ifNull(final_cost, 0)) + additional + dispute
      gmv = (cfc.nil? ? (fc || 0.0) : cfc) + (acfc || 0.0) + (dcfc || 0.0)

      # Valor final con ajuste = if(bdp != 0, bdp + company, total_company_final_cost)
      valor_ajuste = (bdp && bdp != 0) ? (bdp + (comp_pay || 0.0)) : (tcfc || 0.0)

      est  = num_o_nil(b["estimated_traveled_distance"])
      trav = num_o_nil(b["traveled_distance"])
      distancia = (est && est != 0) ? est : trav

      filas << {
        booking_id:                   id,
        company_id:                   b["company_id"].to_s,
        date_time:                    b["date_time"].to_s,
        scheduled_time:               b["fecha_verdadera"].to_s,
        ciudad:                       b["ciudad"].to_s,
        nombre_compania:              b["nombre_compania"].to_s,
        usuario_tienda:               tienda["name"].to_s,
        direccion_salida:             b["direccion_salida"].to_s,
        direccion_entrega:            b["direccion_entrega"].to_s,
        distancia_recorrida:          distancia,
        estimated_traveled_distance:  est,
        traveled_distance:            trav,
        traveled_time:                num_o_nil(b["traveled_time"]),
        final_service_cost:           cfc || 0.0,
        valor_final_con_ajuste:       valor_ajuste,
        gmv:                          gmv,
        company:                      b["nombre_compania"].to_s,
        ganancia_piloto:              driver_pay,
        ganancia_corporativo:         comp_pay,
        ganancia_total:               (driver_pay && comp_pay) ? driver_pay + comp_pay : nil,
        kam:                          kam ? kam["name"].to_s : "",
        driver_id:                    b["driver_id"].to_s,
        nombre_driver:                piloto["name"].to_s,
        document_type:                piloto["document_type"].to_s,
        cod_identification:           piloto["cod_identification"].to_s,
        val_amount_booking_driver_payment:     bdp,
        val_amount_commission_company_payment: comp_pay,
        vt_name_es:                   b["vt_name_es"].to_s,
        payment_type:                 payment_type(b, bdp),
        business_type:                "B2B",
      }
    end

    filas
  end

  # CASE del SELECT original, en el mismo orden de evaluación.
  def payment_type(b, bdp)
    txt = PAYMENT_CD.fetch(b["payment_method_cd"].to_s, "Other")
    wallet = num_o_nil(b["amount_charged_to_company_wallet"]) || 0.0
    return "Company Wallet" if txt == "Cash"  && bdp && bdp != 0
    return "Company Wallet" if txt == "Other" && bdp && bdp != 0
    return txt              if txt != "Cash"
    return "Company Wallet" if wallet > 0
    "Cash"
  end

  def num_o_nil(v)
    return nil if v.nil?
    return nil if v.is_a?(String) && v.strip.empty?
    Float(v)
  rescue ArgumentError, TypeError
    nil
  end

  # ──────────────────────────────────────────────────────────────────────
  # Agregados
  # ──────────────────────────────────────────────────────────────────────

  # Hoja "Data Pilotos Rent B2B": pivote Driver → Booking con GMV, ganancia
  # corporativa e ingreso del piloto (= GMV − ganancia corporativa).
  def pivote_pilotos(filas)
    filas
      .sort_by { |r| [r[:nombre_driver], r[:driver_id], r[:date_time]] }
      .map { |r|
        corp = r[:ganancia_corporativo] || 0.0
        {
          driver_id:          r[:driver_id],
          nombre_driver:      r[:nombre_driver],
          cod_identification: r[:cod_identification],
          booking_id:         r[:booking_id],
          gmv:                r[:gmv],
          ganancia_corporativa: corp,
          ingreso_piloto:     r[:gmv] - corp,
        }
      }
  end

  # Hoja "Resumen": un cuadro por Payment Type (sin Cash), compañías con la
  # suma de GMV y el cupo (max_wallet_negative) de la hoja Cupo.
  def resumen_por_payment_type(filas, cupo_por_id)
    grupos = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = { nombre: "", company_id: k2, servicios: 0, gmv: 0.0 } } }
    filas.each do |r|
      next if r[:payment_type] == "Cash"
      g = grupos[r[:payment_type]][r[:company_id]]
      g[:nombre]     = r[:nombre_compania] if g[:nombre].empty?
      g[:servicios] += 1
      g[:gmv]       += r[:gmv]
    end

    tipos = ORDEN_PAYMENT_TYPE.select { |t| grupos.key?(t) } + (grupos.keys - ORDEN_PAYMENT_TYPE).sort
    tipos.map do |tipo|
      companias = grupos[tipo].values.map { |c|
        c.merge(gmv: c[:gmv].round(2), cupo: cupo_por_id.fetch(c[:company_id], nil))
      }.sort_by { |c| -c[:gmv] }
      {
        payment_type: tipo,
        companias:    companias,
        servicios:    companias.sum { |c| c[:servicios] },
        total_gmv:    companias.sum { |c| c[:gmv] }.round(2),
        total_cupo:   companias.sum { |c| c[:cupo] || 0.0 }.round(2),
        sin_cupo:     companias.count { |c| c[:cupo].nil? },
      }
    end
  end

  def bloque_cash(filas)
    cash = filas.select { |r| r[:payment_type] == "Cash" }
    { servicios: cash.size, gmv: cash.sum { |r| r[:gmv] }.round(2),
      companias: cash.map { |r| r[:company_id] }.uniq.size }
  end

  def kpis(filas)
    {
      servicios:            filas.size,
      companias:            filas.map { |r| r[:company_id] }.uniq.size,
      pilotos:              filas.map { |r| r[:driver_id] }.uniq.size,
      gmv_total:            filas.sum { |r| r[:gmv] }.round(2),
      ganancia_piloto:      filas.sum { |r| r[:ganancia_piloto] || 0.0 }.round(2),
      ganancia_corporativo: filas.sum { |r| r[:ganancia_corporativo] || 0.0 }.round(2),
      por_payment_type:     filas.group_by { |r| r[:payment_type] }
                                 .transform_values { |v| { servicios: v.size, gmv: v.sum { |r| r[:gmv] }.round(2) } },
    }
  end

  # "Julio" si el rango cae en un solo mes; "1 jul a 15 jul 2026" si no.
  def periodo_texto(filas)
    d1 = (Date.parse(@f[:desde]) rescue nil)
    d2 = (Date.parse(@f[:hasta]) rescue nil)
    return "" unless d1 && d2
    if d1 == d1.beginning_of_month && d2 == d1.end_of_month
      "#{MESES_ES[d1.month]} #{d1.year}"
    elsif d1.year == d2.year
      "#{d1.day} #{MESES_ES[d1.month][0, 3].downcase} a #{d2.day} #{MESES_ES[d2.month][0, 3].downcase} #{d2.year}"
    else
      "#{d1.strftime('%Y-%m-%d')} a #{d2.strftime('%Y-%m-%d')}"
    end
  end
end
