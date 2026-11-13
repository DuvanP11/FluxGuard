FROM alpine:latest

ARG GITHUB_AUTH
ARG FILE_DIR
ARG PATH_HELM
ARG IMAGE_NAME

# Instalación de paquetes necesarios
RUN apk update && \
    apk add --no-cache \
    git \
    yq

# Clonar el repositorio
RUN git clone https://$GITHUB_AUTH@github.com/picap-inc/secrets.git /app
WORKDIR /app/$FILE_DIR

# Configurar Git
RUN git config --global user.email "it@picap.co" && \
    git config --global user.name "It Picap"

# Bump de la imagen + push, tolerante a race conditions con otros workflows.
#
# Estrategia: en lugar de rebasar (que se atasca con conflictos en values.yaml),
# en cada intento se REFRESCA main (reset --hard origin/main) y se RE-APLICA el
# cambio de yq encima. Como es una sola línea idempotente, nunca hay conflicto.
#   - "nothing to commit" (SHA ya bumpeado por otro run) -> exit 0 limpio.
#   - push rechazado por carrera -> refresca y reintenta hasta 6 veces.
RUN set -e; \
    for i in 1 2 3 4 5 6; do \
      git fetch origin main && git reset --hard origin/main; \
      yq -i ".image.repository = \"$IMAGE_NAME\"" "$PATH_HELM"; \
      git add .; \
      if git diff --cached --quiet; then \
        echo "Nada que commitear (la imagen ya está en $IMAGE_NAME). OK."; \
        exit 0; \
      fi; \
      git commit -m "New image version $IMAGE_NAME"; \
      if git push origin main; then \
        echo "push OK en intento $i"; \
        exit 0; \
      fi; \
      echo "[retry $i/6] push rechazado por carrera; refresco main y reintento en $((i*2))s..."; \
      sleep $((i*2)); \
    done; \
    echo "ERROR: push falló tras 6 intentos."; \
    exit 1

# Limpiar paquetes innecesarios
RUN apk del git yq && \
    rm -rf /var/cache/apk/* \
    rm -rf /app/*

CMD ["sh"]
