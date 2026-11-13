Rails.application.routes.draw do

  # ── Health check (k8s liveness/readiness/startup) ──
  # ⚠️ NO BORRAR: los probes de k8s (helm web.yaml) pegan a GET /up.
  # Sin esta ruta, el catch-all `match "*path"` responde 404 → CrashLoopBackOff
  # → rollout ProgressDeadlineExceeded → ArgoCD Degraded. (Regresión rc8 / commit 591924d)
  get "up" => "rails/health#show", as: :rails_health_check

  # ── Frontend ──
  root "pages#dashboard"
  get  "/dashboard.html", to: "pages#dashboard"

  # ── Login con Google (v3.3.182, ver Api::AuthGoogleController) ──
  # Fuera de /api a propósito: son navegaciones del navegador (redirects), no
  # llamadas JSON. La ruta del callback está registrada tal cual en Google Cloud
  # (proyecto portal-monitoreo); si cambia acá, hay que cambiarla allá.
  get "auth/google",                 to: "api/auth_google#iniciar"
  get "auth/google_oauth2/callback", to: "api/auth_google#callback"
  # v3.3.185: vincular la cuenta de Google desde una sesión abierta (POST JSON:
  # pasa por authenticate_user!, incluido el chequeo de Origin).
  post "api/auth/google/vincular",   to: "api/auth_google#vincular"

  # ── API ──
  namespace :api do

    # Status / health
    get  "status",          to: "status#index"
    get  "buscar",          to: "buscar#index"

    # Resumen principal (evasión de comisiones)
    get  "resumen",                to: "resumen#index"
    post "resumen/enviar_email",   to: "resumen#enviar_email"
    get  "recuperacion",           to: "recuperacion#index"
    get  "wallet",                 to: "wallet#index"

    # Bloqueos
    get  "bloqueos",             to: "bloqueos#index"
    # v3.3.137: catálogo de faltas + conteos del período. Sin PII, abierto a todo
    # rol (ver el comentario de BloqueosController#tabla). Va ANTES de
    # "bloqueos/enviar_email" solo por prolijidad: no compiten, uno es GET y el
    # otro POST.
    get  "bloqueos/tabla",       to: "bloqueos#tabla"
    get  "estadisticas_bloqueos",to: "bloqueos#estadisticas"
    post "bloqueos/enviar_email",to: "bloqueos#enviar_email"

    # Pagos
    namespace :pagos do
      get "tc",             to: "/api/pagos#tc"
      get "promo",          to: "/api/pagos#promo"
      # v3.3.127: bandeja de revisión por tipo de pago + consolidado.
      get "bandeja",        to: "/api/pagos#bandeja"
      # v3.3.128: tiempos de pago + Indicador de Gestión de Monitoreo.
      get "tiempos",        to: "/api/pagos#tiempos"
      # v3.3.130: detalle servicio por servicio detrás de cada tarjeta.
      get "bandeja_detalle", to: "/api/pagos#bandeja_detalle"
      # v3.3.132: desglose por mes y país.
      get "bandeja_mensual", to: "/api/pagos#bandeja_mensual"
    end
    get  "pagos_stats",          to: "pagos#stats"
    post "pagos/enviar_email",   to: "pagos#enviar_email"

    # Estafa
    get  "estafa",                to: "estafa#index"
    get  "estafa/carceles",       to: "estafa#carceles"
    # Alertas Cárceles: revisión manual del analista (Sin Novedad / Con Novedad)
    # y las listas blanca/negra que se alimentan de esas marcas.
    get  "estafa/carceles/listas", to: "estafa#carceles_listas"
    post "estafa/carceles/marcar", to: "estafa#carceles_marcar"
    post "estafa/enviar_email",   to: "estafa#enviar_email"

    # Recaudos
    get  "recaudos",                to: "recaudos#index"
    get  "recaudos/resumen",        to: "recaudos#resumen"
    post "recaudos/enviar_email",   to: "recaudos#enviar_email"

    # MoviiRed (acceso restringido: admin/monitoreo/financiero)
    get  "moviired",                to: "moviired#index"
    post "moviired/enviar_email",   to: "moviired#enviar_email"

    # Revisión Cash Out (acceso restringido: admin/monitoreo/financiero)
    get  "cash_out",                to: "cash_out#index"
    post "cash_out/enviar_email",   to: "cash_out#enviar_email"
    post "cash_out/revisar",        to: "cash_out#revisar"
    get  "cash_out/listas",         to: "cash_out#listas"
    get  "cash_out/vision_general", to: "cash_out#vision_general"
    get  "cash_out/rechazos",       to: "cash_out#rechazos"
    # Informe de gerencia (Excel) de la jornada revisada — async + descarga
    get  "cash_out/informe_async",          to: "cash_out#informe_async"
    get  "cash_out/informe_status/:job_id", to: "cash_out#informe_status"

    # Dispersiones (acceso restringido: admin/monitoreo/financiero)
    get  "dispersiones",                 to: "dispersiones#index"
    post "dispersiones/enviar_email",    to: "dispersiones#enviar_email"

    # Reporte OPS CV — bookings Pibox Cruz Verde (acceso restringido)
    get  "reporte_ops_cv",                to: "reporte_ops_cv#index"
    post "reporte_ops_cv/enviar_email",   to: "reporte_ops_cv#enviar_email"
    # v3.3.36: download async (soluciona 502 cuando hay > 5k servicios)
    get  "reporte_ops_cv/exportar_async",        to: "reporte_ops_cv#exportar_async"
    get  "reporte_ops_cv/export_status/:job_id", to: "reporte_ops_cv#export_status"
    # v3.3.43: load async (soluciona "Failed to fetch" / 502 cuando query CH > 60s)
    get  "reporte_ops_cv/cargar_async",          to: "reporte_ops_cv#cargar_async"
    get  "reporte_ops_cv/cargar_status/:job_id", to: "reporte_ops_cv#cargar_status"
    # v3.3.44: email status polling (soluciona silent failure en enviar_email)
    get  "reporte_ops_cv/enviar_email_status/:job_id", to: "reporte_ops_cv#enviar_email_status"

    # v3.3.23: Bonos de Ayuda Voluntaria (acceso restringido)
    get  "bonos_ayuda",                   to: "bonos_ayuda_voluntaria#index"
    post "bonos_ayuda/enviar_email",      to: "bonos_ayuda_voluntaria#enviar_email"

    # v3.3.28: Saldo Recaudos (acceso restringido) — balance mensual Recaudos vs Servicios B2B.
    namespace :saldo_recaudos do
      get  "estadisticas",         to: "/api/saldo_recaudos#estadisticas"
      get  "query_recaudos",       to: "/api/saldo_recaudos#query_recaudos"
      get  "query_transacciones",  to: "/api/saldo_recaudos#query_transacciones"
      get  "informe_general",      to: "/api/saldo_recaudos#informe_general"
      get  "job_status/:job_id",   to: "/api/saldo_recaudos#job_status"
    end
    post "saldo_recaudos/enviar_email",   to: "saldo_recaudos#enviar_email"
    # v3.3.48: email status polling
    get  "saldo_recaudos/enviar_email_status/:job_id", to: "saldo_recaudos#enviar_email_status"

    # v3.3.29: Comisiones Recaudo (acceso restringido) — informe mensual 9 hojas.
    namespace :comisiones_recaudo do
      get  "estadisticas",         to: "/api/comisiones_recaudo#estadisticas"
      get  "query_recaudos",       to: "/api/comisiones_recaudo#query_recaudos"
      get  "query_comision",       to: "/api/comisiones_recaudo#query_comision"
      get  "informe_general",      to: "/api/comisiones_recaudo#informe_general"
      get  "job_status/:job_id",   to: "/api/comisiones_recaudo#job_status"
    end
    post "comisiones_recaudo/enviar_email",   to: "comisiones_recaudo#enviar_email"
    # v3.3.44: email status polling
    get  "comisiones_recaudo/enviar_email_status/:job_id", to: "comisiones_recaudo#enviar_email_status"

    # Comisión por Recaudo CV (acceso restringido) — informe de facturación
    # de Cruz Verde, 2 hojas, réplica de la plantilla del cliente.
    namespace :comision_recaudo_cv do
      get  "estadisticas",       to: "/api/comision_recaudo_cv#estadisticas"
      get  "informe_general",    to: "/api/comision_recaudo_cv#informe_general"
      get  "job_status/:job_id", to: "/api/comision_recaudo_cv#job_status"
    end
    post "comision_recaudo_cv/enviar_email", to: "comision_recaudo_cv#enviar_email"

    # Facturación Rent Corporativo (Informes → Facturación) — reemplaza al
    # script Python "Facturación Rent Corporativo <Mes>.xlsx". Excel 4 hojas.
    namespace :rent_corporativo do
      get  "estadisticas",       to: "/api/rent_corporativo#estadisticas"
      get  "informe_general",    to: "/api/rent_corporativo#informe_general"
      get  "job_status/:job_id", to: "/api/rent_corporativo#job_status"
    end
    post "rent_corporativo/enviar_email", to: "rent_corporativo#enviar_email"

    # Bodega Storage SMU (sidebar) — registro diario manual; es la fuente de
    # Storage SMU (dashboard_bodega_smu).
    namespace :bodega_smu do
      get  "mes",      to: "/api/bodega_smu#mes"
      post "guardar",  to: "/api/bodega_smu#guardar"
      post "eliminar", to: "/api/bodega_smu#eliminar"
      post "cierre",   to: "/api/bodega_smu#cierre"
      get  "clientes", to: "/api/bodega_smu#clientes"
      post "cliente",  to: "/api/bodega_smu#cliente"
      post "cliente_eliminar", to: "/api/bodega_smu#cliente_eliminar"
      get  "guardado", to: "/api/bodega_smu#guardado"
      post "importar", to: "/api/bodega_smu#importar"
    end

    # Storage SMU (Informes → Storage) — facturación de almacenamiento por
    # cliente y mes. Solo lectura: lee la Bodega, calcula en el navegador y
    # sincroniza el resultado en dashboard_storage_facturacion (Excel/email).
    namespace :storage_smu do
      get  "resumen",  to: "/api/storage_smu#resumen"
      get  "registro", to: "/api/storage_smu#registro"
      get  "bodega",   to: "/api/storage_smu#bodega"
      get  "clientes", to: "/api/storage_smu#clientes"
      post "sincronizar", to: "/api/storage_smu#sincronizar"
      get  "excel",    to: "/api/storage_smu#excel"
      post "enviar_email", to: "/api/storage_smu#enviar_email"
    end

    # Informes → Saldos Picash (Confirmaciones de Saldos Picash, cortes mensuales).
    namespace :saldos_picash do
      get  "cortes",             to: "/api/saldos_picash#cortes"
      get  "resumen",            to: "/api/saldos_picash#resumen"
      get  "detalle",            to: "/api/saldos_picash#detalle"
      post "generar_corte",      to: "/api/saldos_picash#generar_corte"
      get  "excel",              to: "/api/saldos_picash#excel"
      get  "job_status/:job_id", to: "/api/saldos_picash#job_status"
      post "enviar_email",       to: "/api/saldos_picash#enviar_email"
    end

    # v3.3.30: Recaudos y Dispersiones (acceso restringido) — informe mensual 7 hojas.
    namespace :recaudos_dispersiones do
      get  "estadisticas",         to: "/api/recaudos_dispersiones#estadisticas"
      get  "query_dispersiones",   to: "/api/recaudos_dispersiones#query_dispersiones"
      get  "query_recaudos",       to: "/api/recaudos_dispersiones#query_recaudos"
      get  "informe_general",      to: "/api/recaudos_dispersiones#informe_general"
      get  "job_status/:job_id",   to: "/api/recaudos_dispersiones#job_status"
    end
    post "recaudos_dispersiones/enviar_email",   to: "recaudos_dispersiones#enviar_email"

    # v3.3.31: Estado de Cuenta SURTITODO (acceso restringido) — informe mensual 3 hojas con logo.
    namespace :estado_cuenta do
      get  "estadisticas",             to: "/api/estado_cuenta#estadisticas"
      get  "query_recaudos",           to: "/api/estado_cuenta#query_recaudos"
      get  "query_valor_mensajeria",   to: "/api/estado_cuenta#query_valor_mensajeria"
      get  "informe_general",          to: "/api/estado_cuenta#informe_general"
      get  "job_status/:job_id",       to: "/api/estado_cuenta#job_status"
    end
    post "estado_cuenta/enviar_email", to: "estado_cuenta#enviar_email"

    # v3.3.52: Validador de Dispersiones (submódulo Cash Out)
    namespace :validador_dispersiones do
      get  "cargar_async",                 to: "/api/validador_dispersiones#cargar_async"
      get  "cargar_status/:job_id",        to: "/api/validador_dispersiones#cargar_status"
      get  "exportar_async",               to: "/api/validador_dispersiones#exportar_async"
      get  "export_status/:job_id",        to: "/api/validador_dispersiones#export_status"
      get  "enviar_email_status/:job_id",  to: "/api/validador_dispersiones#enviar_email_status"
    end
    post "validador_dispersiones/enviar_email", to: "validador_dispersiones#enviar_email"

    # v3.3.110: Asistente Picap v2.0 (LLM con Ollama)
    namespace :asistente do
      post "chat",   to: "/api/asistente#chat"
      get  "status", to: "/api/asistente#status"
    end

    # v3.3.58: PICAP CAMPAIGN VALIDATOR — pagos de campaña con datos reales de CH
    namespace :campaign_validator do
      get  "cargar_async",          to: "/api/campaign_validator#cargar_async"
      get  "cargar_status/:job_id", to: "/api/campaign_validator#cargar_status"
      # v3.3.89: sincrónica para consulta de servicios de un piloto
      get  "servicios_piloto",      to: "/api/campaign_validator#consulta_servicios"
      # v3.3.94: auditor de TyC — recibe estructura parseada + driver_id, devuelve veredicto
      post "auditar_tyc",           to: "/api/campaign_validator#auditar_tyc"
    end

    # v1.0: CAMPAÑAS ACTIVAS — todas las campañas (campaigns) clasificadas Activa/Vencida
    namespace :campanas_activas do
      get "cargar",    to: "/api/campanas_activas#cargar"
      # v1.1: submódulo Pilotos Ganadores (pagos de campaña por piloto en un rango)
      get "ganadores", to: "/api/campanas_activas#ganadores"
      # v3.3.140: desglose de servicios de un piloto ganador (pasajero, IMEI,
      # llegada al destino y pasajero repetido en el mismo día)
      get "servicios_piloto", to: "/api/campanas_activas#servicios_piloto"
      # v3.3.141: export completo del submódulo Pilotos Ganadores (CSV o Excel,
      # una hoja por tarjeta). Va por POST porque el front manda lo que tiene en
      # pantalla — miles de pilotos con su detalle no entran en un query string.
      post "exportar_ganadores", to: "/api/campanas_activas#exportar_ganadores"
      # Novedades de pago de Pilotos Ganadores: lista que llena Monitoreo con
      # los pilotos que NO debieron ganar la campaña. Histórico: solo se
      # consulta y se inserta, no hay ruta de borrado ni de edición.
      get  "novedades",           to: "/api/campanas_activas#novedades"
      post "novedades",           to: "/api/campanas_activas#registrar_novedades"
      get  "novedades_tendencia", to: "/api/campanas_activas#novedades_tendencia"
      post "novedades_informe",   to: "/api/campanas_activas#novedades_informe"
    end

    # v3.3.56: Consolidado Cash Out (submódulo Cash Out)
    namespace :consolidado_cash_out do
      get  "cargar_async",                 to: "/api/consolidado_cash_out#cargar_async"
      get  "cargar_status/:job_id",        to: "/api/consolidado_cash_out#cargar_status"
      get  "exportar_async",               to: "/api/consolidado_cash_out#exportar_async"
      get  "export_status/:job_id",        to: "/api/consolidado_cash_out#export_status"
      get  "enviar_email_status/:job_id",  to: "/api/consolidado_cash_out#enviar_email_status"
    end
    post "consolidado_cash_out/enviar_email", to: "consolidado_cash_out#enviar_email"

    # v3.3.24: MINTIC — reporte trimestral B2B (acceso restringido)
    namespace :mintic do
      get  "detallado_query",        to: "/api/mintic#detallado_query"
      get  "detallado_facturas",     to: "/api/mintic#detallado_facturas"
      get  "informe_general",        to: "/api/mintic#informe_general"
      get  "exportar",               to: "/api/mintic#exportar"
      get  "job_status/:job_id",     to: "/api/mintic#job_status"
    end
    post "mintic/upload_facturas",   to: "mintic#upload_facturas"
    post "mintic/enviar_email",      to: "mintic#enviar_email"

    # Auditoría Pibox
    namespace :auditoria do
      get    "comisiones",  to: "/api/auditoria#comisiones"
      get    "creditos",    to: "/api/auditoria#creditos"
      get    "exportar",    to: "/api/auditoria#exportar"
      post   "resolver",    to: "/api/auditoria#resolver"
      delete "resolver",    to: "/api/auditoria#desresolver"
      # v3.3.149: Clientes Sin Tarifas. Estadística y detalle salen de la misma
      # respuesta, igual que comisiones y créditos.
      get    "sin_tarifas",           to: "/api/auditoria#sin_tarifas"
      get    "sin_tarifas/exportar",  to: "/api/auditoria#exportar_sin_tarifas"
      # v3.3.150: Comerciales. La estadística y el listado de clientes salen de
      # la MISMA respuesta; /cliente trae la ficha (tarifas, sedes, admins).
      get    "comerciales",          to: "/api/auditoria#comerciales"
      get    "comerciales/cliente",  to: "/api/auditoria#comerciales_cliente"
      # v3.3.151: aparte de /cliente porque es la consulta más cara de la ficha.
      get    "comerciales/pilotos",  to: "/api/auditoria#comerciales_pilotos"
      # v3.3.152: Tarifas. Audita la tarifa mínima (distancia / horas /
      # paquetería) contra el tarifario de Comercial. Una fila por
      # tarifa × modalidad; estadística y detalle en la misma respuesta.
      get    "tarifas",           to: "/api/auditoria#tarifas"
      get    "tarifas/exportar",  to: "/api/auditoria#exportar_tarifas"
      post   "tarifas/ajustada",     to: "/api/auditoria#marcar_tarifa_ajustada"
      post   "tarifas/reporte_chat", to: "/api/auditoria#reporte_chat_tarifas"
    end
    post "auditoria/enviar_email", to: "auditoria#enviar_email"
    post "auditoria/sin_tarifas/enviar_email", to: "auditoria#enviar_email_sin_tarifas"
    post "auditoria/tarifas/enviar_email", to: "auditoria#enviar_email_tarifas"

    # Reconocimiento facial
    get  "reconocimiento",                to: "reconocimiento#index"
    post "reconocimiento/enviar_email",   to: "reconocimiento#enviar_email"

    # Alertas de Cédula
    get  "cedula-alertas",              to: "cedula_alertas#index"
    get  "cedula-alertas/exportar",     to: "cedula_alertas#exportar"
    post "cedula-alertas/enviar_email", to: "cedula_alertas#enviar_email"

    # Pibox
    namespace :pibox do
      get  "servicios",        to: "/api/pibox#servicios"
      get  "alertas",          to: "/api/pibox#alertas"
      get  "export",           to: "/api/pibox#export"
      # v3.3.114: sub-tab Verificación B2B (1 fila por servicio)
      get  "verificacion_b2b", to: "/api/pibox#verificacion_b2b"
      # Submódulo "Alertas por Creación de Servicios" (madrugada + horario sede)
      get  "creacion",         to: "/api/pibox#creacion"
      get  "creacion_export",  to: "/api/pibox#creacion_export"
      get  "creacion_sedes_cv", to: "/api/pibox#creacion_sedes_cv"
      get  "creacion_historico", to: "/api/pibox#creacion_historico"
    end
    post "pibox/enviar_email",   to: "pibox#enviar_email"
    post "pibox/creacion_email", to: "pibox#creacion_email"

    # Control de regalos PiPro (sidebar) — Api::RegalosPiproController
    namespace :regalos_pipro do
      get  "cargar",       to: "/api/regalos_pipro#cargar"
      get  "export",       to: "/api/regalos_pipro#export"
      post "enviar_email", to: "/api/regalos_pipro#enviar_email"
    end

    # Ganancias Piloto Pibox
    namespace :ganancias_piloto do
      get "cargar",       to: "/api/ganancias_piloto#cargar"
      get "estadisticas", to: "/api/ganancias_piloto#estadisticas"
      get "permanencia",  to: "/api/ganancias_piloto#permanencia"
      get "export",       to: "/api/ganancias_piloto#export"
    end

    # Motor de Retención — pagos del descuento de retención al piloto, con la
    # auditoría de las reglas de la campaña (configurables desde la interfaz).
    namespace :retencion do
      get  "cargar",       to: "/api/retencion#cargar"
      get  "export",       to: "/api/retencion#export"
      get  "export_csv",   to: "/api/retencion#export_csv"
      post "enviar_email", to: "/api/retencion#enviar_email"
      get  "enviar_email_status/:job_id", to: "/api/retencion#enviar_email_status"
    end

    # Alerta Saldos — billeteras con saldo por encima del umbral de su moneda.
    # Lee wallet_accounts/wallet_account_transactions y escribe la revisión
    # manual del analista (Sin Novedad / Con Novedad + comentario).
    namespace :alerta_saldos do
      get  "cargar",     to: "/api/alerta_saldos#cargar"
      get  "listas",     to: "/api/alerta_saldos#listas"
      post "marcar",     to: "/api/alerta_saldos#marcar"
      get  "export",     to: "/api/alerta_saldos#export"
      get  "export_csv", to: "/api/alerta_saldos#export_csv"
      post "enviar_email", to: "/api/alerta_saldos#enviar_email"
      get  "enviar_email_status/:job_id", to: "/api/alerta_saldos#enviar_email_status"
    end

# Pagos y Provisiones Claims (Informes → Centro de Reportes) — provisiones,
    # reclamaciones y PQR por booking. Reemplaza al Excel manual
    # Query_Reclamaciones_pagos (acceso restringido).
    namespace :pagos_provisiones_claims do
      get  "cargar",        to: "/api/pagos_provisiones_claims#cargar"
      get  "export",        to: "/api/pagos_provisiones_claims#export"
      get  "export_csv",    to: "/api/pagos_provisiones_claims#export_csv"
      post "enviar_email",  to: "/api/pagos_provisiones_claims#enviar_email"
      get  "enviar_email_status/:job_id", to: "/api/pagos_provisiones_claims#enviar_email_status"
    end
    # v3.3.169: Creación de Dinero — transacciones de billetera creadas desde
    # Trump (from_trump = 'true'), con revisión Sin/Con Novedad y listas
    # blanca/negra. Roles: admin/financiero/monitoreo.
    namespace :creacion_dinero do
      get  "cargar",       to: "/api/creacion_dinero#cargar"
      get  "listas",       to: "/api/creacion_dinero#listas"
      post "marcar",       to: "/api/creacion_dinero#marcar"
      get  "export",       to: "/api/creacion_dinero#export"
      post "enviar_email", to: "/api/creacion_dinero#enviar_email"
      get  "enviar_email_status/:job_id", to: "/api/creacion_dinero#enviar_email_status"
      get  "historico",    to: "/api/creacion_dinero#historico"
    end

    # Conducta Inapropiada (acoso / lenguaje abusivo en chats) — lee tabla del batch
    namespace :conducta_inapropiada do
      get  "cargar",       to: "/api/conducta_inapropiada#cargar"
      get  "estadisticas", to: "/api/conducta_inapropiada#estadisticas"
      get  "export",       to: "/api/conducta_inapropiada#export"
      get  "historico",    to: "/api/conducta_inapropiada#historico"
      # Revisión manual del analista (Sin Novedad / Con Novedad) y las listas
      # blanca/negra que se alimentan de esas marcas.
      get  "listas",       to: "/api/conducta_inapropiada#listas"
      post "marcar",       to: "/api/conducta_inapropiada#marcar"
    end

    # Consulta de Datos — ficha 360° de una cuenta (acceso restringido: admin/monitoreo/activaciones_sac).
    # Busca por id de usuario, documento, placa, celular, correo o IMEI.
    namespace :consulta_datos do
      get "buscar", to: "/api/consulta_datos#buscar"
    end

    # Gamification Picap + Pibox — Score Operacional de Pilotos (página: public/gamification/).
    # El cálculo de un corte corre como job (ranking devuelve running + job_id; status hace polling).
    namespace :gamification do
      get "config",         to: "/api/gamification#configuracion"
      get "ranking",        to: "/api/gamification#ranking"
      get "status/:job_id", to: "/api/gamification#status"
      get "detalle",        to: "/api/gamification#detalle"
      get "buscar",         to: "/api/gamification#buscar"
      get "historial",      to: "/api/gamification#historial"
    end

    # v3.3.165: Extractos Picash — estado de cuenta de una billetera (página:
    # public/extractos-picash/). Roles: admin/financiero/it_tech/rrhh.
    namespace :extractos_picash do
      get  "extracto",                    to: "/api/extractos_picash#extracto"
      get  "buscar",                      to: "/api/extractos_picash#buscar"
      get  "excel",                       to: "/api/extractos_picash#excel"
      get  "pdf",                         to: "/api/extractos_picash#pdf"
      post "enviar_email",                to: "/api/extractos_picash#enviar_email"
      get  "enviar_email_status/:job_id", to: "/api/extractos_picash#enviar_email_status"
    end

    # Exportaciones Excel
    namespace :exportar do
      get  "evasion",       to: "/api/exportar#evasion"
      get  "estafa",        to: "/api/exportar#estafa"
      get  "bloqueos",      to: "/api/exportar#bloqueos"
      get  "pagos",         to: "/api/exportar#pagos"
      get  "recaudos",      to: "/api/exportar#recaudos"
      get  "moviired",      to: "/api/exportar#moviired"
      get  "dispersiones",  to: "/api/exportar#dispersiones"
      get  "reporte_ops_cv",to: "/api/exportar#reporte_ops_cv"
      get  "bonos_ayuda",   to: "/api/exportar#bonos_ayuda"
    end

    # Autenticación
    post "login",           to: "auth#login"
    post "logout",          to: "auth#logout"
    get  "me",              to: "auth#me"
    # v3.3.121: Api::AuthController#subir_foto / #eliminar_foto existían desde
    # siempre (con el path escrito en sus comentarios) pero nunca se declararon
    # acá. Sin ruta, /api/me/foto caía en el catch-all y el perfil mostraba
    # "Error: Ruta no encontrada" al subir la foto.
    post   "me/foto",       to: "auth#subir_foto"
    delete "me/foto",       to: "auth#eliminar_foto"
    post "register",        to: "auth#register"

    # Aprobación de accesos (incidente 2026-10-01). Gate real: es_aprobador.
    # Registrarse NO da acceso; una persona asignada tiene que habilitar.
    get  "aprobaciones",                    to: "aprobaciones#index"
    get  "aprobaciones/aprobadores",        to: "aprobaciones#aprobadores"
    post "aprobaciones/aprobar",            to: "aprobaciones#aprobar"
    post "aprobaciones/rechazar",           to: "aprobaciones#rechazar"
    post "aprobaciones/asignar_aprobador",  to: "aprobaciones#asignar_aprobador"
    post "cambiar_password",to: "auth#cambiar_password"
    post "solicitar_reset", to: "auth#solicitar_reset"
    post "reset_password",  to: "auth#reset_password"

    # Admin
    namespace :admin do
      get    "usuarios",                 to: "/api/admin#usuarios"
      get    "usuario/:usuario/perfil",  to: "/api/admin#usuario_perfil"
      # v3.3.170: alta de usuarios desde el módulo interno. Reemplaza al registro
      # público (deshabilitado): solo un admin crea cuentas.
      post   "crear_usuario",            to: "/api/admin#crear_usuario"
      # v3.3.170: vincula un usuario existente de ClickHouse a una identidad Mongo.
      post   "vincular_clickhouse",      to: "/api/admin#vincular_clickhouse"
      post   "editar_usuario",           to: "/api/admin#editar_usuario"
      post   "restablecer_password",     to: "/api/admin#restablecer_password"
      post   "eliminar_usuario",         to: "/api/admin#eliminar_usuario"
      post   "asignar_rol",              to: "/api/admin#asignar_rol"
    end

    # Calendario (GET para listar, POST para notificar)
    get  "calendario",            to: "calendario#index"
    namespace :calendario do
      post "notificar",     to: "/api/calendario#notificar"
    end

    # Consola interna
    post "console",         to: "console#run"

    # ── Features recientes (cronograma, recursos, audit logs, resumen 360) ──
    # Recursos compartidos
    get    "recursos",                  to: "recursos#index"
    post   "recursos",                  to: "recursos#create"
    put    "recursos/:id",              to: "recursos#update"
    delete "recursos/:id",              to: "recursos#destroy"
    get    "recursos/visibilidad",      to: "recursos#visibilidad"
    get    "recursos/usuarios-portal",  to: "recursos#usuarios_portal"
    post   "recursos/share-bulk",       to: "recursos#share_bulk"
    post   "recursos/:id/share",        to: "recursos#share"

    # Cronograma de tareas recurrentes
    get    "cronograma",                       to: "cronograma#index"
    post   "cronograma",                       to: "cronograma#create"
    put    "cronograma/:id",                   to: "cronograma#update"
    delete "cronograma/:id",                   to: "cronograma#destroy"
    post   "cronograma/:id/marcar-hecho",      to: "cronograma#marcar_hecho"
    post   "cronograma/:id/test",              to: "cronograma#test"

    # Logs de seguridad / auditoría
    post   "audit/log",                 to: "audit#log"
    get    "audit/logs",                to: "audit#logs"
    get    "audit/export",              to: "audit#export"

    # Resumen General (Vista 360)
    get    "resumen-general",                to: "resumen_general#index"
    post   "resumen-general/enviar_email",   to: "resumen_general#enviar_email"

    # ── Centro de Alertas Inteligente (acceso restringido: admin/monitoreo/financiero) ──
    get    "alertas",              to: "alertas#index"
    get    "alertas/contador",     to: "alertas#contador"
    post   "alertas/marcar_todas", to: "alertas#marcar_todas"
    post   "alertas/evaluar",      to: "alertas#evaluar"
    post   "alertas/:id/leer",     to: "alertas#leer"
    post   "alertas/:id/estado",   to: "alertas#estado"
  end

  # ── Manejo de errores ──
  match "*path", to: "application#not_found", via: :all
end
