# Be sure to restart your server when you modify this file.

# Version of your assets, change this if you want to expire all your assets.
Rails.application.config.assets.version = "1.0"

# Add additional assets to the asset load path.
# Rails.application.config.assets.paths << Emoji.images_path

# app/assets/javascripts — el JS que hasta v3.3.122 vivía inline dentro de
# dashboard.html.erb (dashboard.js + dashboard_boot.js).
#
# Rails ya agrega todos los subdirectorios de app/assets al load path
# (Engine: `paths.add "app/assets", glob: "*"`), así que en teoría esta línea
# sobra. Se deja explícita a propósito: el build de assets ocurre dentro del
# Dockerfile, donde un fallo se manifiesta como un despliegue roto y no como un
# error local. Declararlo cuesta una línea y elimina la dependencia de un
# comportamiento implícito del framework.
Rails.application.config.assets.paths << Rails.root.join("app", "assets", "javascripts")

# Precompile additional assets.
# application.js, application.css, and all non-JS/CSS in the app/assets
# folder are already added.
# Rails.application.config.assets.precompile += %w( admin.js admin.css )
