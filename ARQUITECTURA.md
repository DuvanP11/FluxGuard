# Arquitectura — Picap Monitoreo (Rails)

Portal interno de monitoreo de Picap. Aplicación **Ruby on Rails 7.1 / Ruby 3.2.2**
migrada desde el portal original en Python (Flask). Despliega vía Docker.

---

## 1. Resumen en una línea

> El portal **no tiene base de datos propia tipo PostgreSQL/MySQL**. Todo
> (usuarios, roles, recursos, logs y los datos operacionales) vive en una base
> **ClickHouse** externa. El mapeo de permisos por rol está en el código
> (`auth_controller.rb`). Las sesiones son tokens HMAC sin estado. La SQLite
> que aparece en `config/database.yml` es un remanente del scaffold de Rails y
> **no se usa**.

---

## 2. Base de datos: ClickHouse (externa)

Toda la data se lee y escribe en una base **ClickHouse**, accedida por HTTP.

| Parámetro     | Valor                       |
| ------------- | --------------------------- |
| Host          | `clickhouse.picap.io`       |
| Puerto        | `8443` (HTTPS)              |
| Base de datos | `picapmongoprod`            |
| Cliente       | módulo `ClickhouseClient` (`config/initializers/clickhouse.rb`) — Net::HTTP, NO Active Record |

> ⚠️ `config/database.yml` declara SQLite porque es el default de `rails new`.
> La app **no usa Active Record para datos**. No hay modelos con tablas. La
> SQLite queda vacía.

### 2.1 Tablas propias del portal

Creadas y administradas por el portal — son su data:

| Tabla                          | Contenido                                          |
| ------------------------------ | -------------------------------------------------- |
| `dashboard_users`              | usuarios del portal, roles, password (hash SHA-256) |
| `dashboard_recursos`           | biblioteca de queries / enlaces / notas            |
| `cronograma_tareas`            | tareas programadas (recordatorios por email)       |
| `dashboard_audit_log`          | logs de auditoría (quién hizo qué; TTL 365 días)   |

### 2.2 Tablas operacionales de Picap (solo lectura)

El portal las consulta pero NO las administra (pertenecen a la operación de Picap):

`bookings`, `passengers`, `passengers_w_data`, `wallet_account_transactions`,
`driver_suspensions`, `passenger_suspensions`, `packages`, `sessions`,
`companies`, `company_authorization_logs`, `fare_configs`, `service_types`,
`countries`, `cities`, `vehicles`, `vehicle_types`,
`driver_vehicle_enrollments`, `alertas_reconocimiento`.

---

## 3. Usuarios, roles y permisos

### 3.1 Dónde vive cada cosa

| Qué                                | Dónde                                                       |
| ---------------------------------- | ----------------------------------------------------------- |
| Usuarios del portal                | Tabla `dashboard_users` (ClickHouse)                        |
| Contraseñas                        | `dashboard_users.password_hash` — hash **SHA-256**          |
| Rol de cada usuario                | `dashboard_users.rol`                                       |
| Permisos de cada rol (qué módulos) | **En código**: constante `ROLES_ACCESO` en `app/controllers/api/auth_controller.rb` |
| Sesiones activas                   | **En ningún lado** — tokens HMAC stateless                  |

### 3.2 Roles disponibles y sus accesos

Definidos en `app/controllers/api/auth_controller.rb` → `ROLES_ACCESO`:

| Rol          | Módulos a los que accede                                                          |
| ------------ | --------------------------------------------------------------------------------- |
| `admin`      | monitoreo, conversor, estafa, bloqueos, pagos, recaudos, retencion, auditoria, cashout, rf, pibox, admin |
| `monitoreo`  | monitoreo, conversor, estafa, bloqueos, recaudos, retencion, rf                   |
| `sac`        | estafa, bloqueos, rf                                                              |
| `financiero` | pagos, recaudos, retencion, auditoria                                             |
| `pibox`      | recaudos, auditoria, pibox                                                        |
| `pendiente`  | (sin accesos — usuario recién registrado, pendiente de aprobación)                |

**Para cambiar permisos de un rol** → editar `ROLES_ACCESO` y redesplegar.
**Para cambiar el rol de un usuario** → actualizar la fila en `dashboard_users`.

### 3.3 Autenticación (flujo)

1. `POST /api/login` con `{usuario, password}`.
2. Se consulta `dashboard_users` por `usuario`.
3. Se compara `SHA-256(password)` contra `password_hash`.
4. Si coincide → se emite un **token HMAC-SHA256 stateless** que contiene
   `{usuario, rol, timestamp}` firmado con el secreto de sesión (ver abajo).
5. El cliente guarda el token y lo envía en cada request como header `X-Token`.
6. El servidor valida el token **matemáticamente** (verifica la firma HMAC y
   que no haya expirado). No hay tabla de sesiones.
7. El rol NO se toma del token (ahí quedó congelado el del login): se resuelve
   contra `dashboard_users` con caché de 60s, así un cambio de rol aplica sin
   re-login. Un usuario con `activo=0` pierde la sesión en el acto.

**Vigencia** (`AuthService`): `SESSION_TTL` = 7 días de INACTIVIDAD y
`SESSION_MAX` = 30 días desde el login (tope absoluto). Mientras la persona
trabaja, el token se re-emite solo cada 30 min y vuelve en el header
`X-Token-Renovado`.

**El secreto de firma vive en ClickHouse** (`dashboard_config`, clave
`token_secret`), no en el entorno. Si ese secreto cambia, TODOS los tokens
emitidos dejan de validar → 401 → el portal saca de sesión a todo el mundo,
admins incluidos (la firma se valida antes de mirar el rol). Eso pasó dos veces
por leerlo de un env que el chart regeneraba en cada deploy. La tabla es
append-only y se lee la fila más antigua, así que el valor no puede rotar solo.
Orden de resolución: `dashboard_config` → `secret_key_base` → `TOKEN_SECRET` →
constante. `GET /api/status` publica `sesion.huella` y `sesion.origen` para poder
verificar, sin autenticarse, que todos los pods firman con el mismo secreto.

Lógica en `app/services/auth_service.rb`.

---

## 4. Variables de entorno requeridas

El servicio **no arranca** sin estas. Se configuran en el panel del hosting
(ej. Render → Environment), nunca se commitean al repo.

| Variable                | Propósito                                            |
| ----------------------- | ---------------------------------------------------- |
| `CLICKHOUSE_HOST`       | host de la base ClickHouse                           |
| `CLICKHOUSE_PORT`       | puerto (8443)                                        |
| `CLICKHOUSE_USERNAME`   | usuario de ClickHouse                                |
| `CLICKHOUSE_PASSWORD`   | password de ClickHouse                               |
| `CLICKHOUSE_DATABASE`   | nombre de la base (`picapmongoprod`)                 |
| `CLICKHOUSE_SECURE`     | `true` — fuerza HTTPS                                |
| `CLICKHOUSE_READ_TIMEOUT` | timeout de queries en segundos (default 300)       |
| `TOKEN_SECRET`          | fallback de la clave HMAC de sesión — el valor real vive en `dashboard_config` (ver 3.3) |
| `RAILS_MASTER_KEY`      | desencripta `config/credentials.yml.enc`             |
| `SMTP_EMAIL`            | cuenta de envío de emails (Cronograma)               |
| `SMTP_PASSWORD`         | password/app-password SMTP                           |
| `SMTP_HOST`             | servidor SMTP (ej. `smtp.gmail.com`)                 |
| `SMTP_PORT`             | puerto SMTP (465 SSL / 587 TLS)                      |

---

## 5. Estructura de la aplicación

```
app/
  controllers/
    application_controller.rb     # helpers: ch, limpiar, desde_param, auth
    api/
      auth_controller.rb          # login, logout, /me + ROLES_ACCESO
      admin_controller.rb         # gestión de usuarios del portal
      resumen_controller.rb       # módulo Evasión de comisión
      wallet_controller.rb        # módulo Wallet / penalidades
      bloqueos_controller.rb      # módulo Bloqueos + Estadística General
      pagos_controller.rb         # módulo Pagos TC + PromoCode
      estafa_controller.rb        # módulo Servicios Estafa
      recaudos_controller.rb      # módulo Validación de recaudos
      auditoria_controller.rb     # módulo Auditorías Comisiones + Créditos
      pibox_controller.rb         # módulo Pibox B2B (alertas de fraude)
      reconocimiento_controller.rb# módulo Reconocimiento Facial
      recuperacion_controller.rb  # módulo Recuperación de penalidades
      cedula_alertas_controller.rb# módulo Alertas de Cédula
      resumen_general_controller.rb # Resumen 360° (KPIs de todos los módulos)
      recursos_controller.rb      # biblioteca de recursos
      cronograma_controller.rb    # tareas programadas
      audit_controller.rb         # logs de auditoría
      exportar_controller.rb      # exportaciones a Excel
  services/
    auth_service.rb               # tokens HMAC + hash de passwords
    queries_service.rb            # TODAS las queries SQL de ClickHouse
    motivo_mapper.rb              # mapeo de motivos de bloqueo
    excel_export_service.rb       # generación de archivos .xlsx (caxlsx)
config/
  initializers/clickhouse.rb      # módulo ClickhouseClient (conexión HTTP)
  routes.rb                       # rutas /api/* + health check /up
```

---

## 6. Despliegue

- **Runtime**: Docker (Dockerfile estándar de Rails 7.1, multi-stage).
- **Servidor web**: Puma (`bundle exec puma -C config/puma.rb`).
- **Health check**: `GET /up` (Rails 7.1 built-in, devuelve 200 si vive).
- **Build**: `bin/render-build.sh` (`bundle install` + `assets:precompile`).
- El portal lee el mismo ClickHouse que usaba el portal Python — no hubo
  migración de datos, solo de código.

---

## 7. Qué NO está en este sistema

- **No hay base de datos relacional propia** (Postgres/MySQL). La SQLite del
  scaffold no se usa.
- **No hay tabla de sesiones** — la autenticación es stateless (HMAC).
- **Los backups de las tablas operacionales** (`bookings`, `passengers`, etc.)
  son responsabilidad del equipo de infraestructura/data de Picap que
  administra el cluster `clickhouse.picap.io`, no del portal.
