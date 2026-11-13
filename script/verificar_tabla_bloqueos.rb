# script/verificar_tabla_bloqueos.rb
# Chequea el catálogo de TablaBloqueos contra MotivoMapper SIN levantar Rails
# (este Mac tiene Ruby 2.6 y el portal corre en 3.x; los dos archivos son Ruby
# plano sin dependencias, así que se cargan con `load` a secas).
#
#   ruby script/verificar_tabla_bloqueos.rb
#
# Falla con exit 1 si un motivo citado en la tabla no existe en MotivoMapper
# (typo → fila en 0 para siempre), si un motivo está en dos filas (doble conteo)
# o si un motivo del mapeo se quedó sin fila y sin excusa (se iría al balde de
# "otros" y la tabla dejaría de explicar el total).
raiz = File.expand_path("..", __dir__)
load File.join(raiz, "app/services/motivo_mapper.rb")
load File.join(raiz, "app/services/tabla_bloqueos.rb")

problemas = TablaBloqueos.verificar!

filas   = TablaBloqueos::GRUPOS.sum { |g| g[:filas].size }
motivos = TablaBloqueos.motivos_cubiertos.size
puts "Catálogo: #{TablaBloqueos::GRUPOS.size} grupos · #{filas} faltas · #{motivos} motivos unidos"

if problemas.empty?
  puts "OK — el catálogo cierra contra MotivoMapper."
  exit 0
end

problemas.each do |tipo, lista|
  puts "\n#{tipo}:"
  lista.each { |m| puts "  - #{m}" }
end
exit 1
