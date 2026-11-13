# app/controllers/api/status_controller.rb
require "socket"

module Api
  class StatusController < ApplicationController
    # Momento en que arrancó ESTE proceso. En producción eager_load está activo,
    # así que la clase se carga en el boot y el valor es el arranque del pod.
    # Sirve para distinguir "me sacó de sesión porque el pod se reinició" de
    # "me sacó de sesión por otra razón".
    BOOT_AT = Time.now

    # Cuánto se cachea el ping a ClickHouse. v3.3.170: /api/status es público (no
    # exige token, a propósito, para poder diagnosticar por qué te sacaron de
    # sesión). Antes le pegaba a ClickHouse en CADA hit, así que un bucle sin
    # token —y exento del rate-limit general— ataba hilos de Puma esperando el
    # round-trip y era un DoS amplificado contra la base. Ahora el resultado se
    # cachea unos segundos: muchos hits seguidos comparten una sola consulta.
    PING_TTL = 10

    @ping_mutex = Mutex.new
    @ping_cache = { at: nil, ok: nil }

    class << self
      attr_reader :ping_mutex, :ping_cache
    end

    def index
      ok = ping_clickhouse_cacheado
      if ok
        render json: { ok: true, status: "online", updated_at: Time.now.iso8601, sesion: sesion_diag }
      else
        # Sin e.message: el error crudo de ClickHouse filtra detalles de conexión
        # en un endpoint público. El detalle queda en el log del pod.
        render json: { ok: false, status: "degraded", sesion: sesion_diag }, status: :service_unavailable
      end
    end

    private

    def ping_clickhouse_cacheado
      ahora = Time.now.to_f
      self.class.ping_mutex.synchronize do
        c = self.class.ping_cache
        return c[:ok] if c[:at] && (ahora - c[:at]) < PING_TTL
      end

      ok = begin
        ch.query("SELECT version()")
        true
      rescue => e
        Rails.logger.error("[status] ClickHouse no responde: #{e.class}: #{e.message}")
        false
      end

      self.class.ping_mutex.synchronize { self.class.ping_cache.merge!(at: ahora, ok: ok) }
      ok
    end

    private

    # v3.3.131: diagnóstico del secreto de firma de sesión.
    #
    # Va sin autenticar, en el mismo /api/status, exactamente porque hay que
    # poder consultarlo CUANDO YA TE SACARON DE SESIÓN — un endpoint que exige
    # token no sirve para diagnosticar por qué el token dejó de valer.
    #
    # No filtra nada: `huella` es un HMAC de etiqueta fija truncado a 8 hex, no
    # es reversible ni sirve para firmar. `origen` es una etiqueta y `host` es el
    # nombre del pod.
    #
    # Cómo se usa: pegarle varias veces seguidas y comparar.
    #   · huellas distintas entre respuestas → los pods NO comparten el secreto
    #     (cada request que caiga en el pod equivocado da 401).
    #   · la huella cambia después de un deploy o reinicio → el secreto rota, y
    #     ahí está el motivo de que a todos los saquen de sesión.
    #   · origen distinto de 'clickhouse' → dashboard_config no está disponible y
    #     estamos con el fallback (revisar el log del pod: la línea
    #     "[AuthService] secreto de sesión resuelto").
    def sesion_diag
      {
        huella:     AuthService.secreto_huella,
        origen:     AuthService.secreto_origen,
        host:       Socket.gethostname,
        arranco_en: BOOT_AT.iso8601,
        ttl_horas:  AuthService::SESSION_TTL / 3600,
        max_horas:  AuthService::SESSION_MAX / 3600,
      }
    rescue => e
      { error: e.class.name }
    end
  end
end
