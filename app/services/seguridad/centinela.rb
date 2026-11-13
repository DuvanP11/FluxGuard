# app/services/seguridad/centinela.rb
#
# v3.3.180 (post-incidente 1-oct) — Detección de ataques EN VIVO.
#
# El 1-oct una sola IP probó inyecciones contra /api/login y /api/register
# durante más de cuatro horas y nadie se enteró hasta después: la auditoría
# guardaba los intentos, pero nadie la miraba en el momento, y el Centro de
# Alertas solo se evalúa cuando alguien tiene la campana abierta (o por cron).
#
# El Centinela mira CADA request (lo alimenta lib/middleware/centinela_middleware.rb)
# y lleva, por IP, una ventana deslizante de señales sospechosas. Cuando una IP
# cruza un umbral, la alerta sale EN ESE MOMENTO, sin esperar a nadie:
#
#   · campana  → fila crítica/alta en dashboard_alertas (módulo "seguridad")
#   · correo   → a los admin, por el mismo canal que el Centro de Alertas
#   · chat     → espacio de Google Chat (webhook en GOOGLE_CHAT_WEBHOOK_SEGURIDAD)
#   · bloqueo  → 1 h para la IP, SOLO ante inyección inequívoca y SIN sesión
#
# Señales (ventana VENTANA_SEG por IP):
#   :inyeccion  payload inequívoco de SQLi en path/query/body  → umbral 1
#   :sondeo     pide archivos sensibles o rutas de otros stacks
#               (/.env, /.git, /.aws, *.php, wp-admin, ../)     → umbral 2
#   :payload    XSS (<script>, javascript:, onerror=)          → umbral 3
#   :param      400 por parámetro rechazado por la validación   → umbral 5
#   :auth       401 en el login, o 401 de un request que no trajo
#               NINGUNA credencial (un script)                  → umbral 10
#   :prohibido  403 de un request sin sesión válida             → umbral 15
#
# Por qué :auth y :prohibido no cuentan todo: cuando a alguien se le vence la
# sesión, el portal dispara 10-20 requests en paralelo y TODOS dan 401 (el
# front siempre manda X-Token, aunque sea la marca 'cookie'); y alguien con
# contraseña temporal recibe 403 en cada módulo hasta cambiarla. Contarlos
# haría sonar la alarma todas las mañanas con usuarios legítimos.
#   :limite     429 de Rack::Attack                             → umbral 3
#   :escaneo    404 (rutas que no existen)                      → umbral 30
#
# Estado en memoria del proceso, como Rack::Attack: con varios pods cada uno
# cuenta y bloquea por su lado. Para un atacante que martilla, alcanza: todos
# los pods ven el patrón enseguida.
require "net/http"
require "json"

module Seguridad
  module Centinela
    VENTANA_SEG   = 300           # 5 min
    BLOQUEO_SEG   = 3600          # 1 h
    REALERTA_SEG  = 3600          # una alerta por IP y nivel cada hora
    MAX_IPS       = 5_000         # tope de memoria ante un barrido de IPs
    MAX_MUESTRAS  = 8

    UMBRALES = {
      inyeccion: 1, sondeo: 2, payload: 3, param: 5, auth: 10, prohibido: 15, limite: 3, escaneo: 30,
    }.freeze

    NOMBRES = {
      inyeccion: "inyección SQL", sondeo: "sondeos de archivos sensibles (.env, .git, .php…)",
      payload: "payloads XSS",
      param: "parámetros rechazados", auth: "fallos de autenticación (401)",
      prohibido: "accesos prohibidos (403)", limite: "bloqueos por exceso de peticiones (429)",
      escaneo: "rutas inexistentes (404, escaneo)",
    }.freeze

    # Inequívocos: no aparecen en texto normal ni en base64. Son lo que se usó el
    # 1-oct (UNION que fabrica filas, lectura de system.tables/columns) y los
    # clásicos de cualquier herramienta automática.
    INYECCION = [
      /\bunion\b[\s(\/*]+(all[\s(\/*]+)?select\b/i,
      /\bsystem\s*\.\s*(tables|columns|databases|users|processes|query_log|settings)\b/i,
      /\binformation_schema\b/i,
      /\b(sleep|pg_sleep|benchmark)\s*\(\s*\d/i,
      /\bwaitfor\s+delay\b/i,
      /'\s*(or|and)\s+'?\w+'?\s*(=|like)\s*'?\w+/i,      # ' or '1'='1  /  ' and 1=1
      /'\s*(or|and)\s+\d+\s*[=<>]\s*\d+/i,
      /;\s*(drop|truncate|alter|insert|delete|update|create|grant)\s/i,
      /\b(load_file|into\s+(out|dump)file)\b/i,
      /'\s*(--|\/\*)/,                                     # cierra el literal y comenta el resto
      /\bselect\b.{1,120}\bfrom\b.{1,120}\b(dashboard_users|bank_accounts|system)\b/im,
    ].freeze

    # v3.3.184: sondeos = pedidos que NINGÚN usuario del portal hace: archivos de
    # configuración/secretos, rutas de otros stacks (el portal es Rails: un
    # .php es siempre un bot) y path traversal. Se miran SOLO en el path y la
    # query, nunca en el body: un mensaje que menciona ".env" no es un sondeo.
    # Desde 2 sondeos sin sesión la IP se bloquea 1 h (ver evaluar): los bots
    # que barren internet buscando .env dejan de pegarle al portal enseguida.
    SONDEO = [
      %r{(\A|/)\.(env|git|aws|ssh|svn|hg|htpasswd|htaccess|DS_Store|npmrc|docker)([/.]|$)}i,
      %r{/etc/(passwd|shadow|hosts)}i,
      %r{(\A|/)(wp-admin|wp-login|wp-content|wp-includes|xmlrpc\.php|phpmyadmin|pma|cgi-bin|vendor/phpunit|actuator|server-status|solr|jenkins|manager/html|boaform|HNAP1)(/|$|\.|\?)}i,
      /\.(php\d?|asp|aspx|jsp|cgi|pl)(\?|$)/i,
      %r{(\A|/)(config|credentials|secrets?|backup|dump|database|db)\.(json|ya?ml|sql|zip|tar|gz|bak|ini|xml|conf|txt)$}i,
      /\.\.[\/\\]/, /%2e%2e(%2f|%5c|\/)/i,
      /\$\{jndi:/i,
    ].freeze

    PAYLOAD = [
      /<\s*script\b/i, /\bjavascript\s*:/i, /\bon(error|load|mouseover)\s*=/i,
    ].freeze

    @mutex     = Mutex.new
    @senales   = {}   # ip => { tipo => [ts, ...] }
    @muestras  = {}   # ip => [ "POST /api/login 401 …", ... ]
    @alertadas = {}   # "ip|nivel" => ts
    @bloqueos  = {}   # ip => hasta (Time)
    @barrido   = Time.at(0)

    class << self
      # ── Bloqueo ──────────────────────────────────────────────────────────
      def bloqueada?(ip, ahora = Time.now)
        @mutex.synchronize do
          hasta = @bloqueos[ip]
          return false unless hasta
          return true if hasta > ahora

          @bloqueos.delete(ip)
          false
        end
      end

      # ── Clasificación de un request ya respondido ────────────────────────
      # texto: path + query + body (ya decodificados). autenticado: la cookie /
      # X-Token valida. Devuelve los tipos registrados (para tests).
      def observar(ip:, metodo:, path:, status:, texto:, autenticado:, trae_credencial: autenticado,
                   usuario: "", user_agent: "", ahora: Time.now)
        return [] if ip.to_s.empty? || path == "/up"

        tipos = clasificar(path: path, status: status, texto: texto,
                           autenticado: autenticado, trae_credencial: trae_credencial)
        return [] if tipos.empty?

        muestra = "#{ahora.utc.strftime('%H:%M:%S')} #{metodo} #{path} → #{status}" \
                  "#{usuario.to_s.empty? ? '' : " (#{usuario})"} #{extracto(texto)}"
        disparos = @mutex.synchronize do
          barrer(ahora)
          tipos.each { |t| registrar(ip, t, ahora) }
          m = (@muestras[ip] ||= [])
          m << muestra
          m.shift while m.size > MAX_MUESTRAS
          evaluar(ip, autenticado, ahora)
        end
        disparos.each { |d| disparar(d.merge(ip: ip, user_agent: user_agent, usuario: usuario)) }
        tipos
      end

      def clasificar(path:, status:, texto:, autenticado: false, trae_credencial: false)
        tipos = []
        tipos << :inyeccion if INYECCION.any? { |re| texto.match?(re) }
        ruta = texto.split("\n", 3).first(2).join("\n")   # path + query, sin body
        tipos << :sondeo    if SONDEO.any? { |re| ruta.match?(re) }
        tipos << :payload   if !tipos.include?(:inyeccion) && PAYLOAD.any? { |re| texto.match?(re) }
        api = path.start_with?("/api/")
        case status.to_i
        when 400 then tipos << :param if api
        when 401 then tipos << :auth if ruta_login?(path) || !trae_credencial
        when 403 then tipos << :prohibido unless autenticado
        when 404 then tipos << :escaneo
        when 429 then tipos << :limite
        end
        tipos
      end

      def ruta_login?(path)
        path.match?(%r{\A/+api/+login/*(\.json)?\z}i)
      end

      # IPs que nunca se bloquean: si el ingress no pasara bien la IP real, todo
      # el tráfico aparecería con una IP interna y bloquearla sería tumbar el
      # portal para todos. Igual se alerta, avisando que la IP es interna.
      def ip_interna?(ip)
        ip.start_with?("10.", "127.", "192.168.", "::1", "fc", "fd") ||
          ip.match?(/\A172\.(1[6-9]|2\d|3[01])\./)
      end

      # Solo para tests.
      def reiniciar!
        @mutex.synchronize { @senales.clear; @muestras.clear; @alertadas.clear; @bloqueos.clear }
      end

      private

      def registrar(ip, tipo, ahora)
        if !@senales.key?(ip) && @senales.size >= MAX_IPS
          @senales.delete(@senales.keys.first)   # la más vieja (orden de inserción)
        end
        (@senales[ip] ||= Hash.new { |h, k| h[k] = [] })[tipo] << ahora
      end

      # Devuelve los disparos nuevos para esta IP (0 o 1), ya con el bloqueo
      # aplicado si corresponde. Corre dentro del mutex.
      def evaluar(ip, autenticado, ahora)
        conteos = (@senales[ip] || {}).transform_values do |ts|
          ts.reject! { |t| ahora - t > VENTANA_SEG }
          ts.size
        end.reject { |_, n| n.zero? }
        cruzados = conteos.select { |t, n| n >= UMBRALES[t] }
        return [] if cruzados.empty?

        nivel = cruzados.key?(:inyeccion) ? "critica" : "alta"
        clave = "#{ip}|#{nivel}"
        return [] if @alertadas[clave] && ahora - @alertadas[clave] < REALERTA_SEG

        @alertadas[clave] = ahora
        bloquear = (cruzados.key?(:inyeccion) || cruzados.key?(:sondeo)) && !autenticado && !ip_interna?(ip)
        @bloqueos[ip] = ahora + BLOQUEO_SEG if bloquear
        [{ nivel: nivel, conteos: conteos, cruzados: cruzados.keys, bloqueada: bloquear,
           autenticado: autenticado, muestras: (@muestras[ip] || []).dup, ahora: ahora }]
      end

      def barrer(ahora)
        return if ahora - @barrido < 60

        @barrido = ahora
        @senales.delete_if { |_, por_tipo| por_tipo.values.all? { |ts| ts.all? { |t| ahora - t > VENTANA_SEG } } }
        @muestras.select! { |ip, _| @senales.key?(ip) }
        @alertadas.delete_if { |_, t| ahora - t > REALERTA_SEG }
        @bloqueos.delete_if { |_, hasta| hasta <= ahora }
      end

      def extracto(texto)
        t = texto.to_s.gsub(/\s+/, " ").strip
        t.empty? ? "" : "· #{t[0, 160]}"
      end

      # ── Salida: campana + correo (en un hilo: nunca demora la respuesta) ──
      def disparar(d)
        Rails.logger.error("[Centinela] #{d[:nivel].upcase} ip=#{d[:ip]} #{d[:conteos].inspect} " \
                           "bloqueada=#{d[:bloqueada]} autenticado=#{d[:autenticado]}")
        alerta = construir_alerta(d)
        # v3.3.181: Google Chat va PRIMERO y en su propio hilo: es el aviso más
        # rápido de ver, y no debe depender de que ClickHouse o Resend estén bien.
        Thread.new { notificar_google_chat(alerta, d) }
        Thread.new do
          id = SecureRandom.uuid
          registrar_auditoria(alerta, d)
          Alertas::Centro.upsert(alerta, id: id, creado_en_sql: "now()", email_enviado: 0,
                                         estado: "pendiente", usuario_responsable: "")
          Alertas::Centro.enviar_correos([alerta.merge(id: id)])
        rescue => e
          Rails.logger.error("[Centinela] no se pudo emitir la alerta: #{e.class}: #{e.message}")
        end
      end

      # ── Auditoría (v3.3.183) ─────────────────────────────────────────────
      # La alerta decía "revisá la auditoría de esa IP", pero el Centinela no
      # escribía ahí: la auditoría solo tenía acciones de usuarios del portal y
      # un bot que pide /.env no es uno. Ahora cada alerta deja UNA fila (no una
      # por request: durante un ataque serían cientos de INSERT) con la IP en la
      # columna `ip` y en el texto de la acción —que es donde busca el panel—,
      # el user-agent y los últimos requests. Se encuentra en Panel Admin →
      # Auditoría filtrando el módulo "seguridad" o buscando la IP.
      def registrar_auditoria(alerta, d)
        esc = ->(v) { QueriesService.lit(v.to_s) }
        detalles = { ip: d[:ip], severidad: d[:nivel], conteos: d[:conteos], bloqueada: d[:bloqueada],
                     autenticado: d[:autenticado], usuario: d[:usuario], muestras: d[:muestras] }.to_json
        ClickhouseClient.query(<<~SQL)
          INSERT INTO #{Auditable::TABLA_AUDIT}
          (id, ts, usuario, rol, tipo, modulo, accion, detalles, ip, user_agent)
          VALUES
          ('#{SecureRandom.uuid}', now(), 'centinela', '', 'other', 'seguridad',
           '#{esc.(alerta[:titulo].to_s[0, 200])}', '#{esc.(detalles[0, 4000])}',
           '#{esc.(d[:ip].to_s[0, 64])}', '#{esc.(d[:user_agent].to_s[0, 300])}')
        SQL
      rescue => e
        Rails.logger.error("[Centinela] no se pudo registrar en la auditoría: #{e.class}: #{e.message}")
      end

      # ── Google Chat (webhook entrante de un espacio) ─────────────────────
      # La URL del webhook trae su propia key + token: quien la tenga puede
      # escribir en el espacio, así que es un SECRETO. Vive en la variable de
      # entorno (secreto de Kubernetes), nunca en el repo. Sin variable → no-op.
      ENV_GOOGLE_CHAT = "GOOGLE_CHAT_WEBHOOK_SEGURIDAD"

      def notificar_google_chat(alerta, d)
        url = ENV[ENV_GOOGLE_CHAT].to_s
        return if url.empty?

        uri = URI(url)
        req = Net::HTTP::Post.new(uri, "Content-Type" => "application/json; charset=UTF-8")
        req.body = { text: texto_google_chat(alerta, d) }.to_json
        resp = Net::HTTP.start(uri.hostname, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
          http.request(req)
        end
        return if resp.is_a?(Net::HTTPSuccess)

        Rails.logger.error("[Centinela] Google Chat respondió #{resp.code}: #{resp.body.to_s[0, 200]}")
      rescue => e
        # Nunca loguear la URL: lleva el token del webhook.
        Rails.logger.error("[Centinela] no se pudo avisar a Google Chat: #{e.class}")
      end

      def texto_google_chat(alerta, d)
        icono = d[:nivel] == "critica" ? "🔴" : "🟠"
        estado = if d[:bloqueada] then "🚫 *IP bloqueada 1 hora* (automático)."
                 elsif d[:autenticado] then "⚠️ Viene de una sesión válida: *no se bloqueó*."
                 elsif ip_interna?(d[:ip]) then "⚠️ No se bloqueó: la IP es interna (podría ser el ingress, no el atacante)."
                 else "ℹ️ No se bloqueó: actividad sospechosa pero no concluyente. El bloqueo automático es para inyección SQL y sondeo de archivos sensibles."
                 end
        [
          "#{icono} *#{d[:nivel] == "critica" ? "Crítica" : "Alta"} — #{alerta[:titulo]}*",
          "",
          alerta[:descripcion].to_s[0, 1500],
          "",
          estado,
          "*Qué hacer:* #{alerta[:accion_recomendada]}",
          "#{EmailService::APP_URL}?view=admin",
        ].join("\n")
      end

      def construir_alerta(d)
        ip      = d[:ip]
        detalle = d[:conteos].sort_by { |_, n| -n }.map { |t, n| "#{n} #{NOMBRES[t]}" }.join(", ")
        quien   = d[:autenticado] ? "con sesión válida#{d[:usuario].to_s.empty? ? '' : " (#{d[:usuario]})"}" : "sin sesión"
        interna = ip_interna?(ip) ? " ⚠️ La IP es interna: puede ser el ingress y no el atacante real." : ""
        titulo  = if d[:cruzados].include?(:inyeccion)
                    "Intento de inyección SQL desde #{ip}"
                  elsif d[:cruzados].include?(:sondeo)
                    "Escaneo de archivos sensibles desde #{ip}"
                  else
                    "Actividad sospechosa desde #{ip}"
                  end
        accion = if d[:bloqueada]
                   "La IP quedó BLOQUEADA 1 hora en este pod. En Panel Admin → Auditoría buscá la IP (módulo \"seguridad\") y, si vuelve, pedile a IT bloquearla en el ingress."
                 elsif d[:autenticado]
                   "Viene de una sesión válida: NO se bloqueó (podría ser un usuario legítimo). Revisá qué hizo ese usuario y, si no reconocés la actividad, desactivá la cuenta."
                 else
                   "En Panel Admin → Auditoría, buscá la IP o filtrá el módulo \"seguridad\". Si el patrón sigue, pedile a IT bloquearla en el ingress."
                 end
        {
          evento_key:         "seguridad|portal|ataque|#{ip}|#{d[:nivel]}|#{d[:ahora].utc.strftime('%Y-%m-%dT%H')}",
          modulo:             "seguridad",
          submodulo:          "portal",
          tipo_alerta:        "ataque",
          severidad:          d[:nivel],
          titulo:             titulo,
          descripcion:        "#{titulo}, #{quien}, en los últimos #{VENTANA_SEG / 60} min: #{detalle}." \
                              "#{interna} Últimos requests: #{d[:muestras].last(5).join(' | ')}",
          accion_recomendada: accion,
          modulo_target:      "admin",          # Panel Admin → pestaña Auditoría
          tab_target:         "audit",
          roles:              "admin",
          metadata:           { ip: ip, conteos: d[:conteos], bloqueada: d[:bloqueada],
                                autenticado: d[:autenticado], usuario: d[:usuario],
                                user_agent: d[:user_agent].to_s[0, 300], muestras: d[:muestras] }.to_json,
        }
      end
    end
  end
end
