# The official Pode image plus the app files and dnsmasq for the optional DNS server.
ARG PODE_IMAGE=badgerati/pode:latest
FROM ${PODE_IMAGE}
LABEL io.hass.type="app" io.hass.arch="amd64" io.hass.version="0.5.1"
RUN apt-get update && apt-get install -y --no-install-recommends dnsmasq-base && rm -rf /var/lib/apt/lists/*
COPY app /app
EXPOSE 11000 8099 53/udp 53/tcp 45000-45015/udp
CMD ["pwsh", "-NoProfile", "-File", "/app/server.ps1"]
