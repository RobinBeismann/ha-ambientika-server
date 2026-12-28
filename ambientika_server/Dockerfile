# The official Pode image contains everything; Home Assistant only needs the app files inside.
ARG PODE_IMAGE=badgerati/pode:latest
FROM ${PODE_IMAGE}
LABEL io.hass.type="app" io.hass.arch="amd64" io.hass.version="0.2.0"
COPY app /app
EXPOSE 11000 8099 53/udp 53/tcp
CMD ["pwsh", "-NoProfile", "-File", "/app/server.ps1"]
