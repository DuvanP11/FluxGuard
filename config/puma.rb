# This configuration file will be evaluated by Puma. The top-level methods that
# are invoked here are part of Puma's configuration DSL. For more information
# about methods provided by the DSL, see https://puma.io/puma/Puma/DSL.html.

# Puma can serve each request in a thread from an internal thread pool.
# The `threads` method setting takes two numbers: a minimum and maximum.
# Any libraries that use thread pools should be configured to match
# the maximum value specified for Puma. Default is set to 5 threads for minimum
# and maximum; this matches the default thread size of Active Record.
# Default 10, no 5. La carga de este portal es I/O-bound: casi todo el tiempo de
# un request se va ESPERANDO a ClickHouse por HTTP (read_timeout 120-600s según
# el módulo), y durante esa espera Ruby libera el GIL — o sea, más hilos casi no
# cuestan CPU y sí dan headroom de concurrencia.
#
# Con 5 hilos y WEB_CONCURRENCY=1, cinco reportes pesados simultáneos ocupaban
# TODO el pool: el request #6 quedaba en cola y —lo grave— `GET /up` también,
# porque el health check es un request de Rails como cualquier otro. Probe
# timeout → k8s mata el pod → CrashLoopBackOff sin que ClickHouse ni el pod
# estuvieran realmente saturados de CPU.
#
# Tope de 10 (no más) por memoria: los módulos pesados materializan resultados
# de 30-50MB en RAM por job. Para subir de acá hay que conocer el limits.memory
# del pod (chart picap-monitoring) y/o poner un semáforo a los Thread.new.
max_threads_count = ENV.fetch("RAILS_MAX_THREADS") { 10 }
min_threads_count = ENV.fetch("RAILS_MIN_THREADS") { max_threads_count }
threads min_threads_count, max_threads_count

# ⚠️ Worker count DEBE ser 1 por defecto.
# Los módulos async (Reporte OPS CV, MINTIC, Saldo Recaudos, Comisiones,
# Cash Out, etc.) guardan el estado de los jobs en variables de clase en
# memoria del proceso (@@export_jobs, @@load_jobs, ...). Con varios workers
# Puma, cada worker tiene su PROPIA copia: el job se crea en el worker A y el
# polling de estado cae en el worker B → "Job no encontrado o expirado".
# Por eso el default es 1 (antes era physical_processor_count, que en pods con
# >1 CPU forkeaba varios workers y rompía las descargas). Render ya usaba
# WEB_CONCURRENCY=1; esto lo hace el default también en k8s.
# Si algún día se necesita escalar, mover el estado de los jobs a un store
# compartido (Redis/ClickHouse) ANTES de subir WEB_CONCURRENCY.
if ENV["RAILS_ENV"] == "production"
  worker_count = Integer(ENV.fetch("WEB_CONCURRENCY") { 1 })
  workers worker_count if worker_count > 1
end

# Specifies the `worker_timeout` threshold that Puma will use to wait before
# terminating a worker in development environments.
worker_timeout 3600 if ENV.fetch("RAILS_ENV", "development") == "development"

# Specifies the `port` that Puma will listen on to receive requests; default is 3000.
port ENV.fetch("PORT") { 3000 }

# Specifies the `environment` that Puma will run in.
environment ENV.fetch("RAILS_ENV") { "development" }

# Specifies the `pidfile` that Puma will use.
pidfile ENV.fetch("PIDFILE") { "tmp/pids/server.pid" }

# Allow puma to be restarted by `bin/rails restart` command.
plugin :tmp_restart
