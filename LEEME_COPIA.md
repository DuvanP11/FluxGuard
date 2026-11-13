# Portal de Monitoreo (Rails) — copia del software

Copia del código de `picap-inc/picap-monitoreo-rails` (rama `main`, 13 de noviembre de 2026). Es solo el software:
no incluye credenciales, llaves ni datos alojados.

## Qué se dejó fuera o se vació
- `config/credentials.yml.enc` (credenciales cifradas) y cualquier `.env` / `master.key`: no están. Usa `.env.example` como guía y define tus propios valores.
- `storage/development.sqlite3` (una base SQLite de desarrollo que estaba en el repo): no se incluye.
- `lib/templates/saldos_picash_plantilla.xlsx`: era un Excel de 29 MB con datos reales de saldos; no se incluye (el generador de Saldos Picash lo necesita: hay que proveer una plantilla propia).
- `config/horarios_cv.json`: quedó vacío (`"sedes": {}`); se regenera desde el Excel de Directorio CV con la tarea de `lib/tasks/horarios.rake`.
- Se reemplazaron por valores de ejemplo correos, teléfonos y un id de piloto que aparecían en comentarios y en el `.env.example`.
- Sin historial de git del repositorio original (esta copia empieza en un commit nuevo).

## Cómo levantarlo (resumen)
1. Ruby (ver `.ruby-version` / `Gemfile`), `bundle install`.
2. Copia `.env.example` a `.env` y completa ClickHouse, SMTP, etc. con tus valores.
3. `bin/rails server`. Las tablas propias del portal están en `db/clickhouse/*.sql`.
