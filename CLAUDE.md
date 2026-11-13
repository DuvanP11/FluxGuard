# picap-monitoreo-rails

App Rails 7.1 de monitoreo Picap. Se despliega vía ArgoCD (app `picap-monitoring`,
chart en `secrets/picap-infra/k8s/apps/helm/picap-monitoring`) al cluster **k8s-apps**.

## ⚠️ Reglas que NO se deben romper

### 1. La ruta `GET /up` NO se debe borrar
`config/routes.rb` DEBE contener, antes del catch-all:

```ruby
get "up" => "rails/health#show", as: :rails_health_check
```

- Los probes de Kubernetes (`startupProbe`/`livenessProbe`/`readinessProbe` en
  `helm/picap-monitoring/templates/web.yaml`) pegan a `GET :3000/up`.
- Sin esa ruta, el catch-all final `match "*path", to: "application#not_found"`
  responde **404** → el probe falla → **CrashLoopBackOff** →
  `ProgressDeadlineExceeded` en el Deployment → **ArgoCD Degraded**.
- Ya pasó una vez: el commit `591924d` (v3.3.24-rc8) la borró por accidente y
  desde rc8 hasta rc11 (`78fc4c4`) la app quedó crasheando en producción.

### 2. El catch-all va siempre al FINAL de `routes.rb`
`match "*path", to: "application#not_found", via: :all` captura todo lo no
definido; cualquier ruta nueva (incluida `/up`) debe declararse antes.

## GitHub Actions: solo runners propios (regla obligatoria)

Todo job de `.github/workflows/` corre en los runners propios de Picap (ARC en el clúster k8s-shared-oci), nunca en los de GitHub:

- `runs-on: self-hosted` → amd64. Es el reemplazo directo de `ubuntu-latest` y la opción por defecto.
- `runs-on: heavy-duty-arm` → arm64. Solo si el job necesita ARM (por ejemplo, construir imágenes para nodos Ampere).
- Prohibido `ubuntu-*`, `windows-*`, `macos-*` o cualquier runner hospedado por GitHub: se cobran por minuto. En septiembre de 2026 costaron USD 17,69, casi todo por CI que podía correr en los runners propios.

El runner es Ubuntu 24.04 efímero (un pod por job) con Docker, `build-essential`, `libyaml-dev`, `git`, `jq`, `python3` y `sudo`. No trae PostgreSQL, Redis, Node, Ruby ni Chrome: usa `services:` con `ports:` para las bases de datos, `actions/setup-node`, `ruby/setup-ruby`, `browser-actions/setup-chrome` o `npx playwright install --with-deps chromium`.

El hook `.claude/hooks/require_self_hosted_runners.py` (declarado en `.claude/settings.json`) bloquea escribir un workflow con un runner de GitHub. No lo desactives; si un caso de verdad necesita otro runner, pídelo a infraestructura.
