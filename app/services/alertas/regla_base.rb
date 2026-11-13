# app/services/alertas/regla_base.rb
# Clase base para las reglas de negocio del Centro de Alertas.
#
# Cada módulo del portal aporta UNA o más reglas subclaseando esta clase y
# definiendo #evaluar. El Centro (Alertas::Centro) las descubre vía
# Alertas::Registro y las corre — no hay acoplamiento entre módulos ni con el
# centro. Agregar un módulo nuevo = crear una subclase en reglas/ y registrarla.
#
# Contrato de #evaluar: devuelve un Array de Hashes de alerta (o [] si no hay
# novedad). Cada Hash se construye con #construir_alerta, que calcula la
# evento_key determinística usada para deduplicar (mismo evento → mismo key →
# UPSERT, sin correos repetidos).
#
# Robustez: el Centro envuelve cada #evaluar en un rescue individual, así una
# regla que falle (query mala, tabla inexistente) NO tumba a las demás.

module Alertas
  class ReglaBase
    SEVERIDADES = %w[critica alta media informativa].freeze

    # ── Metadatos que cada subclase sobreescribe (con overrides por defecto) ──
    def modulo        = raise(NotImplementedError, "#{self.class} debe definir #modulo")
    def submodulo     = ""
    def codigo        = self.class.name.split("::").last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
    def modulo_target = ""          # viewKey del SPA para navegar (switchView)
    def tab_target    = ""
    def roles         = "admin,monitoreo,financiero"

    # Reglas "pesadas" (queries lentas sobre tablas grandes) sólo corren en el
    # rake/CronJob (force=true), NO en el path on-demand del contador, para que
    # el endpoint de la campana se mantenga liviano. Default: liviana.
    def pesada? = false

    # Devuelve [Hash, ...]. Subclase obligada a implementar.
    def evaluar = raise(NotImplementedError, "#{self.class} debe definir #evaluar")

    private

    def ch = ClickhouseClient

    # Construye un hash de alerta normalizado + evento_key determinística.
    #   entidad: identifica QUÉ dispara la alerta (país, sede, tipo…) — parte del key
    #   periodo: ventana temporal del evento (día, hora, mes…) — parte del key
    def construir_alerta(severidad:, tipo_alerta:, titulo:, descripcion:,
                         accion_recomendada: "", entidad: "", periodo: "",
                         metadata: {})
      sev = severidad.to_s.downcase
      sev = "media" unless SEVERIDADES.include?(sev)
      {
        evento_key:         evento_key(entidad, periodo),
        modulo:             modulo,
        submodulo:          submodulo,
        tipo_alerta:        tipo_alerta.to_s,
        severidad:          sev,
        titulo:             titulo.to_s,
        descripcion:        descripcion.to_s,
        accion_recomendada: accion_recomendada.to_s,
        modulo_target:      modulo_target,
        tab_target:         tab_target,
        roles:              roles,
        metadata:           metadata.is_a?(String) ? metadata : metadata.to_json,
      }
    end

    # modulo|submodulo|codigo|entidad|periodo  → estable para un mismo evento.
    def evento_key(entidad, periodo)
      [modulo, submodulo, codigo, entidad, periodo].map { |p| p.to_s.gsub("|", "/") }.join("|")
    end
  end
end
