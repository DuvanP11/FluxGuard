source "https://rubygems.org"

ruby "3.2.2"

# Bundle edge Rails instead: gem "rails", github: "rails/rails", branch: "main"
gem "rails", "~> 8.1.4"

# The original asset pipeline for Rails [https://github.com/rails/sprockets-rails]
gem "sprockets-rails"

gem "mongoid", "~> 9.1"

gem "dotenv-rails"

gem "rack-cors"

gem "faraday"

gem "faraday-net_http"

# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 5.0"

# Use JavaScript with ESM import maps [https://github.com/rails/importmap-rails]
gem "importmap-rails"

# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"

# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"

# Build JSON APIs with ease [https://github.com/rails/jbuilder]
gem "jbuilder"

# Use Redis adapter to run Action Cable in production
# gem "redis", ">= 4.0.1"

# Use Kredis to get higher-level data types in Redis [https://github.com/rails/kredis]
# gem "kredis"

# ── Autenticación (incidente 2026-10-01) ────────────────────────────────────
# Hasta v3.3.169 el login era propio: la contraseña se guardaba como SHA-256 SIN
# SAL en ClickHouse (dashboard_users) y se comparaba a mano. Cuando se filtraron
# 14 hashes, romperlos fue cuestión de una tabla arcoíris — SHA-256 está hecho
# para ser rápido, que es justo lo que no querés en una contraseña.
#
# Devise sobre Mongoid aporta bcrypt (con sal y factor de costo), bloqueo por
# intentos fallidos y recuperación con tokens de un solo uso. Mongo ya estaba
# aprovisionado y sin usar; ClickHouse nunca debió ser el almacén de identidad
# (es append-only, no tiene claves únicas, y por eso un INSERT inyectado podía
# crear un admin).
gem "devise", "~> 4.9"
gem "bcrypt", "~> 3.1"

# Límite de intentos en login, registro y recuperación. No había NADA: el
# atacante pudo probar contra /api/login todo lo que quiso durante 4 horas.
gem "rack-attack"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[ windows jruby ]

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Use Active Storage variants [https://guides.rubyonrails.org/active_storage_overview.html#transforming-images]
# gem "image_processing", "~> 1.2"

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[ mri windows ]
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"

  # Add speed badges [https://github.com/MiniProfiler/rack-mini-profiler]
  # gem "rack-mini-profiler"

  # Speed up commands on slow machines / big apps [https://github.com/rails/spring]
  # gem "spring"

end

gem "caxlsx"

