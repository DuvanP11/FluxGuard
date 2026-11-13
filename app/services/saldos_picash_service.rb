# app/services/saldos_picash_service.rb
# Confirmaciones de Saldos Picash — Informes → Saldos Picash.
#
# Replica el proceso manual "SALDOS-01-31 <MES>.xlsx" (validado contra agosto 2026:
# 489/489 validaciones, incluidas las tablas dinámicas refrescadas en Excel).
#
# Cortes: cada "Generar corte" corre Q_SALDOS_PICASH para el mes, arma la hoja BASE
# y la guarda en dashboard_saldos_picash_corte (una fila por billetera). Resúmenes,
# detalle, Excel y email leen el ÚLTIMO corte del mes, así los números no cambian
# después. v3.3.199: SALDO_ACTUAL es el saldo AL CIERRE del mes (último día 23:59:59 Bogotá): balance de hoy
# menos lo movido después del cierre, así da igual el día en que se genere (antes era el saldo del momento).
#
# Reglas de BASE (derivadas del Excel oficial de agosto 2026):
#   RESULTADO  BUSCARV(USER_ID; Tabla1; 3; exacto) — Tabla1 = hoja HOMOLOGACIÓN de la
#              plantilla; sin distinguir mayúsculas, primera coincidencia, celda vacía → 0.
#              Sin coincidencia: "NO ENCONTRADO".
#   TYPE_USER  por prioridad: Tabla1 = Corporativa → Corporativa; is_admin → Empleado;
#              Tabla1 = Prueba → Prueba (sin casos en agosto); billetera de compañía
#              (origen = company) → Company; SERVICIOS > 0 → Driver; si no → Passenger.
#   TYPE       el de la query; vacío (sin servicios completados) → Rent.
#   VALORES    SALDO_ACTUAL >= 0 → POSITIVO, si no NEGATIVO.
#   CRUCE      PICASH_TYPE del mismo USER_ID en el último corte del mes anterior (#N/A si no está).
#   KEY        PICASH_TYPE = CRUCE.
# Compatible con Ruby 2.6 (se prueba fuera de la app).

require "json"
require "set"

class SaldosPicashService
  TABLA = "picapmongoprod.dashboard_saldos_picash_corte".freeze
  NO_ENCONTRADO = "NO ENCONTRADO".freeze
  NA = "#N/A".freeze
  EPOCA = Time.utc(1899, 12, 30)
  COLUMNAS_TABLA = %w[mes generado_en generado_por fuente cruce_modo fila type picash_type transaction_type
                      transaction_id ultima_tx saldo saldo_actual currency user_id name company_name id_company
                      fecha servicios type_user resultado valores empleado cruce key_val origen regla_type_user
                      literales].freeze
  # Vistas del portal = hojas del Excel con tablas dinámicas vigentes (orden del libro).
  NOMBRES_VISTA = {
    "USER" => "User", "COMPANY" => "Company", "EMPLEADOS - CORPORATIVA Y TEST" => "Empleados · Corporativa · Test",
    "DRIVERS RENT Y PIBOX" => "Drivers Rent y Pibox", "NICARAGUA" => "Nicaragua", "MEXICO" => "México",
  }.freeze
  LOTE_INSERT = 5_000

  # v3.3.186: un corte cargado desde el Excel oficial es LA verdad de ese mes y
  # gana siempre sobre uno generado desde ClickHouse, aunque el generado sea más
  # nuevo. Antes se leía "el más reciente": el 29/09 y el 02/10 alguien presionó
  # "Generar corte" para agosto (ya cerrado) y el portal pasó a mostrar User
  # positivos Rent $41,1 M / Pibox $0 en vez de los $17,0 M / $709.700 oficiales.
  # Generarlo de nuevo no reproduce un mes pasado: SALDO_ACTUAL, servicios y TYPE
  # cambian con el tiempo.
  FUENTE_OFICIAL = "excel_oficial".freeze
  # generado_en del corte vigente de cada mes: el oficial más reciente si hay,
  # si no el más reciente a secas (la tupla compara primero si es oficial).
  CORTE_VIGENTE = "argMax(generado_en, (fuente = '#{FUENTE_OFICIAL}', generado_en))".freeze

  def initialize(ch: ClickhouseClient, plantilla: nil, logger: nil)
    @ch = ch
    @plantilla = plantilla
    @logger = logger
  end

  def plantilla
    @plantilla ||= SaldosPicashPlantilla.instancia
  end

  def asegurar_tabla!
    ddl = File.read(Rails.root.join("db/clickhouse/dashboard_saldos_picash_corte.sql")).gsub(/^--.*$/, "")
    @ch.query(ddl)
  rescue => e
    @logger&.warn("[SaldosPicash asegurar_tabla!] no se pudo CREATE (puede ya existir): #{e.message}")
  end

  def self.tabla_inexistente?(e)
    e.message.include?("UNKNOWN_TABLE") || e.message.include?("Code: 60")
  end

  # ── lectura ─────────────────────────────────────────────────────────

  # [{mes, generado, por, origen_datos, n_filas}] del último corte de cada mes, más reciente primero.
  # Los alias no repiten nombres de columna: en ClickHouse `any(x) AS x` da ILLEGAL_AGGREGATION.
  def cortes
    @ch.query(<<~SQL)
      SELECT mes, formatDateTime(generado_en, '%Y-%m-%d %H:%i') AS generado,
             any(generado_por) AS por, any(fuente) AS origen_datos, count() AS n_filas
      FROM #{TABLA}
      WHERE (mes, generado_en) IN (SELECT mes, #{CORTE_VIGENTE} FROM #{TABLA} GROUP BY mes)
      GROUP BY mes, generado_en
      ORDER BY mes DESC
    SQL
  end

  def filas_corte(mes)
    m = esc(mes)
    @ch.query(<<~SQL, timeout: 300)
      SELECT #{COLUMNAS_TABLA.join(', ')}
      FROM #{TABLA}
      WHERE mes = '#{m}' AND generado_en = (SELECT #{CORTE_VIGENTE} FROM #{TABLA} WHERE mes = '#{m}')
      ORDER BY fila
    SQL
  end

  # ¿El mes tiene un corte cargado desde el Excel oficial? (entonces no se genera)
  def corte_oficial?(mes)
    rows = @ch.query("SELECT count() AS n FROM #{TABLA} WHERE mes = '#{esc(mes)}' AND fuente = '#{FUENTE_OFICIAL}'")
    rows.first && rows.first["n"].to_i.positive?
  end

  # Filas de BASE (Arrays de 20, ver SaldosPicashPivots) + literales + metadatos del corte.
  def base(mes)
    crudas = filas_corte(mes)
    return nil if crudas.empty?
    literales = []
    filas = crudas.each_with_index.map do |r, i|
      r["literales"].to_s.split(",").each { |c| literales << [i, c] }
      a_base(r)
    end
    meta = crudas.first
    { filas: filas, literales: literales, cruce_modo: meta["cruce_modo"],
      corte: { mes: mes, generado: meta["generado_en"], generado_por: meta["generado_por"],
               fuente: meta["fuente"], filas: filas.size } }
  end

  def a_base(r)
    key = case r["key_val"] when "TRUE" then true when "FALSE" then false else r["key_val"] end
    [r["type"], r["picash_type"], r["transaction_type"], r["transaction_id"], r["ultima_tx"].to_f, r["saldo"].to_f,
     r["saldo_actual"].to_f, r["currency"], r["user_id"], r["name"], r["company_name"], r["id_company"],
     self.class.serial(r["fecha"]), r["servicios"].to_f, r["type_user"], r["resultado"], r["valores"],
     r["empleado"], r["cruce"], key]
  end

  def self.serial(fecha)
    m = fecha.to_s.match(/\A(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2})/)
    return 0.0 unless m
    (Time.utc(*m.captures.map(&:to_i)) - EPOCA) / 86_400.0
  end

  # ── resúmenes (mismas definiciones que las tablas dinámicas del Excel) ──────

  def vistas(filas)
    por_hoja = {}
    plantilla.pivots_vigentes.each { |p| (por_hoja[p.hoja] ||= []) << p }
    por_hoja.map do |hoja, pivots|
      pos = pivots.find { |p| visibles(p, 16) == ["POSITIVO"] }
      neg = pivots.find { |p| visibles(p, 16) == ["NEGATIVO"] }
      monedas = visibles(pos || neg, 7)
      {
        clave: hoja, nombre: NOMBRES_VISTA.fetch(hoja, hoja),
        moneda: monedas && monedas.size == 1 ? monedas.first : nil,
        filtros: filtros(pos || neg),
        niveles: (pos || neg).filas.map { |i| (pos || neg).campos[i].nombre },
        positivos: tabla(filas, pos), negativos: tabla(filas, neg),
      }
    end
  end

  # Valores visibles de un campo de filtro (nil = todos).
  def visibles(p, indice)
    return nil unless p
    c = p.campos[indice]
    return nil if c.ocultos.empty?
    c.valores.reject { |v| c.ocultos.include?(v) }
  end

  def filtros(p)
    { "PICASH_TYPE" => visibles(p, 1), "CURRENCY" => visibles(p, 7), "TYPE_USER" => visibles(p, 14) }
  end

  def tabla(filas, p)
    return nil unless p
    render, total = SaldosPicashPivots.renderizar(filas, p)
    { tabla: p.nombre, filas: render.map { |r| { etiquetas: r[0...-1], valor: r.last } }, total: total }
  end

  def detalle(filas, hoja, signo, etiquetas, limite = 500)
    p = plantilla.pivots_vigentes.find { |x| x.hoja == hoja && visibles(x, 16) == [signo] }
    return nil unless p
    res, total = SaldosPicashPivots.detalle(filas, p, etiquetas, limite)
    niveles = p.filas.drop(etiquetas.size).map { |i| p.campos[i].nombre }
    { niveles: niveles, filas: res.map { |r| { etiquetas: r[0...-1], valor: r.last } }, total_grupos: total }
  end

  # ── chequeos del corte ───────────────────────────────────────────────
  # v3.3.198: avisos para que un corte mal calculado no pase como bueno. En septiembre 2026
  # la billetera Corporativa "Ajustes Picap" ($26,4 M) cayó en User (corte sin user_id) y el
  # total pasó de $17,7 M a $38,3 M sin que nada lo marcara.
  VARIACION_ALERTA = 0.5      # ±50 % contra el mes anterior
  CONCENTRACION_ALERTA = 0.3  # una sola billetera de persona con ≥30 % del total de la tabla
  PERSONAS = %w[Passenger Driver].freeze

  # filas/vistas: del corte del mes; previas: vistas del mes anterior (nil si no hay corte).
  # → { avisos: [{nivel, texto}], previo: {vista => {positivos:, negativos:}} }
  def chequeos(filas, vistas, previas)
    avisos = []
    sin_uid = filas.count { |f| f[8].to_s.strip.empty? }
    if sin_uid > filas.size * 0.01
      avisos << { nivel: "alerta", texto: "#{sin_uid} de #{filas.size} billeteras sin USER_ID: no cruzan con " \
                                          "HOMOLOGACIÓN y las Corporativas caen en User. Hay que generar el corte de nuevo." }
    end
    previo = {}
    vistas.each do |v|
      ant = previas && previas.find { |x| x[:clave] == v[:clave] }
      previo[v[:clave]] = ant && { positivos: ant[:positivos] && ant[:positivos][:total],
                                   negativos: ant[:negativos] && ant[:negativos][:total] }
      [[:positivos, "POSITIVO"], [:negativos, "NEGATIVO"]].each do |lado, signo|
        t = v[lado]
        next unless t
        etiqueta = "#{v[:nombre]} · #{lado}"
        antes = previo[v[:clave]] && previo[v[:clave]][lado]
        if antes && antes.abs >= 1 && ((t[:total] - antes) / antes.abs).abs >= VARIACION_ALERTA
          avisos << { nivel: "alerta", texto: "#{etiqueta}: #{fmt(t[:total])} contra #{fmt(antes)} del mes anterior " \
                                              "(#{format('%+.0f', (t[:total] - antes) / antes.abs * 100)} %)." }
        end
        p = plantilla.pivots_vigentes.find { |x| x.hoja == v[:clave] && visibles(x, 16) == [signo] }
        mayor = p && SaldosPicashPivots.filtrar(filas, p).max_by { |f| f[6].to_f.abs }
        # Solo personas: en Company/México es normal que una compañía sea casi todo el total.
        next unless mayor && PERSONAS.include?(mayor[14]) && t[:total].abs >= 1 &&
                    mayor[6].to_f.abs / t[:total].abs >= CONCENTRACION_ALERTA
        avisos << { nivel: "alerta", texto: "#{etiqueta}: una sola billetera es el " \
                                            "#{(mayor[6].to_f.abs / t[:total].abs * 100).round} % del total — " \
                                            "#{mayor[9]} (#{mayor[8].to_s.empty? ? 'sin USER_ID' : mayor[8]}, " \
                                            "#{mayor[14]}, #{fmt(mayor[6])}). Revisar si es de esta hoja." }
      end
    end
    { avisos: avisos, previo: previo }
  end

  def self.mes_anterior(mes)
    anio, m = mes.split("-").map(&:to_i)
    m == 1 ? format("%04d-12", anio - 1) : format("%04d-%02d", anio, m - 1)
  end

  def fmt(v)
    entero = v.to_f.round.abs.to_s.reverse.scan(/\d{1,3}/).join(".").reverse
    "#{v.to_f.round.negative? ? '-' : ''}$#{entero}"
  end

  # ── generación de un corte ───────────────────────────────────────────

  def generar_corte(mes, usuario)
    anio, m = mes.split("-").map(&:to_i)
    desde = format("%04d-%02d-01", anio, m)
    hasta = Date.new(anio, m, -1).strftime("%Y-%m-%d")
    t0 = Time.now
    sql = QueriesService.format(QueriesService::Q_SALDOS_PICASH, desde: desde, hasta: hasta)
    crudas = @ch.query(sql, timeout: 1_800)
    raise "La query no devolvió filas para #{mes}" if crudas.empty?
    # v3.3.187: un corte sin user_id es inservible (no cruza con Tabla1 ni con el
    # mes anterior) y se ve "bien" en pantalla. Pasó de septiembre a octubre de
    # 2026 sin que nadie lo notara: mejor fallar con un motivo que guardarlo.
    sin_uid = crudas.count { |r| r["user_id"].to_s.strip.empty? }
    if sin_uid > crudas.size * 0.01
      raise "La query devolvió #{sin_uid} de #{crudas.size} billeteras sin user_id " \
            "(columnas: #{crudas.first.keys.join(', ')}). No se guarda el corte."
    end
    t_query = Time.now - t0
    filas = construir_base(crudas, cruce_previo(mes))
    asegurar_tabla!
    generado_en = Time.now.getlocal("-05:00").strftime("%Y-%m-%d %H:%M:%S")
    insertar(filas, mes, generado_en, usuario.to_s, "clickhouse", "valor")
    { mes: mes, filas: filas.size, generado: generado_en[0, 16], segundos_query: t_query.round(1),
      segundos_total: (Time.now - t0).round(1),
      type_user: filas.each_with_object(Hash.new(0)) { |f, h| h[f["type_user"]] += 1 } }
  end

  # Mapa USER_ID (casefold) → PICASH_TYPE del corte vigente del mes anterior (primera fila de cada usuario).
  # v3.3.187: el vigente (oficial si hay), no el más reciente: para septiembre, el más reciente de agosto era
  # un corte generado con los user_id vacíos y el cruce salía vacío entero.
  def cruce_previo(mes)
    prev = self.class.mes_anterior(mes)
    filas = @ch.query(<<~SQL, timeout: 300)
      SELECT user_id, picash_type FROM #{TABLA}
      WHERE mes = '#{prev}' AND generado_en = (SELECT #{CORTE_VIGENTE} FROM #{TABLA} WHERE mes = '#{prev}')
      ORDER BY fila
    SQL
    mapa = {}
    filas.each { |r| k = r["user_id"].to_s.downcase; mapa[k] = r["picash_type"] unless mapa.key?(k) }
    mapa
  rescue => e
    raise unless self.class.tabla_inexistente?(e)
    {}
  end

  # crudas: filas de Q_SALDOS_PICASH (Hash con claves de la query). → Hashes con las columnas de la tabla.
  def construir_base(crudas, cruce)
    categoria = tabla1_mapa
    ordenadas = crudas.each_with_index.sort_by { |r, i| [self.class.serial(r["fecha"]), i] }.map(&:first)
    ordenadas.each_with_index.map do |r, i|
      uid  = r["user_id"].to_s
      cat  = uid.nil? ? nil : categoria[uid.downcase]
      emp  = verdadero?(r["empleado"])
      serv = r["servicios"].to_f
      tu, regla =
        if cat == "Corporativa" then ["Corporativa", "Tabla1=Corporativa"]
        elsif emp then ["Empleado", "empleado=TRUE"]
        elsif cat == "Prueba" then ["Prueba", "Tabla1=Prueba"]
        elsif r["origen"] == "company" then ["Company", "origen=company"]
        elsif serv > 0 then ["Driver", "servicios>0"]
        else ["Passenger", "servicios=0"]
        end
      picash = r["picash_type"].to_s
      cr = cruce.fetch(uid.downcase, NA)
      {
        "fila" => i + 1, "type" => (r["type"].to_s.empty? ? "Rent" : r["type"].to_s), "picash_type" => picash,
        "transaction_type" => r["transaction_type"].to_s, "transaction_id" => r["transaction_id"].to_s,
        "ultima_tx" => r["ultima_tx"].to_f, "saldo" => r["saldo"].to_f, "saldo_actual" => r["saldo_actual"].to_f,
        "currency" => r["currency"].to_s, "user_id" => uid, "name" => r["name"].to_s,
        "company_name" => r["company_name"].to_s, "id_company" => r["id_company"].to_s, "fecha" => r["fecha"].to_s,
        "servicios" => serv, "type_user" => tu,
        "resultado" => cat.nil? ? NO_ENCONTRADO : (cat.is_a?(String) ? cat : cat.to_s),
        "valores" => r["saldo_actual"].to_f >= 0 ? "POSITIVO" : "NEGATIVO",
        "empleado" => emp ? "TRUE" : "FALSE", "cruce" => cr.to_s,
        "key_val" => cr == NA ? NA : (picash.downcase == cr.to_s.downcase ? "TRUE" : "FALSE"),
        "origen" => r["origen"].to_s, "regla_type_user" => regla, "literales" => "",
      }
    end
  end

  # Tabla1: ID (casefold) → Categoria. Primera coincidencia; celda de categoría vacía → 0 (como BUSCARV).
  def tabla1_mapa
    _, filas = plantilla.tabla("Tabla1")
    mapa = {}
    filas.each do |id, _usuario, cat|
      next if id.nil?
      k = id.is_a?(Float) && (id % 1).zero? ? id.to_i.to_s : id.to_s
      k = k.downcase
      mapa[k] = (cat.nil? || cat == "" ? 0 : cat) unless mapa.key?(k)
    end
    mapa
  end

  def verdadero?(v)
    v == true || v.to_s == "1" || v.to_s.casecmp("true").zero?
  end

  def insertar(filas, mes, generado_en, usuario, fuente, cruce_modo)
    filas.each_slice(LOTE_INSERT) do |lote|
      cuerpo = lote.map do |f|
        f.merge("mes" => mes, "generado_en" => generado_en, "generado_por" => usuario, "fuente" => fuente,
                "cruce_modo" => cruce_modo).to_json
      end.join("\n")
      @ch.query("INSERT INTO #{TABLA} (#{COLUMNAS_TABLA.join(', ')}) FORMAT JSONEachRow\n#{cuerpo}", timeout: 300)
    end
  end

  def esc(v)
    QueriesService.lit(v)
  end
end
