# lib/tasks/horarios.rake
# Regenera el maestro de horarios de Cruz Verde (config/horarios_cv.json) a
# partir del Excel de horarios. Desde ago-2026 la fuente es el "Directorio CV
# <mes> <año>.xlsx" (una fila por tienda, con Cod. Suc); el formato viejo
# "Horarios CV.xlsx" sigue funcionando. Las tiendas que ya no vengan en el
# archivo se conservan con su horario anterior (origen: maestro anterior).
# El submódulo "Alertas por Creación de Servicios" (Regla 2) lee ese JSON vía
# app/services/horarios_cv.rb.
#
# Sin Rails a mano alcanza con:  python3 script/horarios_cv_import.py "<xlsx>"
#
# Uso:
#   rake horarios:import                          # xlsx en ~/Downloads/Horarios CV.xlsx
#   rake horarios:import[/ruta/Horarios.xlsx]     # ruta explícita
#   rake "horarios:import[/ruta/Horarios.xlsx,/ruta/sedes_reales.json]"  # + aliases fuzzy
#
# Requiere Python 3 con openpyxl (pip install openpyxl). El JSON queda commiteado
# en el repo; en producción NO se ejecuta el rake (no hay xlsx allí).
namespace :horarios do
  desc "Regenera config/horarios_cv.json desde el Excel de horarios CV"
  task :import, %i[xlsx sedes] => :environment do |_t, args|
    script = Rails.root.join("script", "horarios_cv_import.py").to_s
    cmd = ["python", script, args[:xlsx], args[:sedes]].compact
    puts "→ #{cmd.join(' ')}"
    ok = system(*cmd)
    abort("✗ Falló la importación (¿python + openpyxl instalados?)") unless ok

    # Sanity check: recargar y reportar cobertura básica.
    HorariosCv.instance_variable_set(:@data, nil)
    if HorariosCv.cargado?
      m = HorariosCv.data["_meta"] || {}
      puts "✓ Maestro cargado: sedes=#{m['sedes']} aliases=#{m['aliases']}"
    else
      abort("✗ El JSON quedó vacío o ilegible")
    end
  end

  desc "Muestra el horario de una sede: rake \"horarios:sede[Cruz Verde Britania]\""
  task :sede, [:nombre] => :environment do |_t, args|
    s = HorariosCv.sede(args[:nombre].to_s)
    if s
      puts "Sede archivo: #{s['nombre_archivo']}"
      %w[lv sab dom fest].each { |d| puts "  #{d}: #{s[d].to_json}" }
    else
      puts "No encontrada. clave normalizada = #{HorariosCv.norm_key(args[:nombre].to_s).inspect}"
    end
  end
end
