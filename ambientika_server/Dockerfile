# The official Pode image plus the app files and dnsmasq for the optional DNS server.
# Pode publishes this image for amd64 only. Its module does not depend on the processor, so
# aarch64 takes the same Microsoft image that Pode builds on and copies the module into it.
ARG PODE_IMAGE=badgerati/pode:latest
FROM --platform=linux/amd64 ${PODE_IMAGE} AS base-amd64

FROM mcr.microsoft.com/dotnet/sdk:10.0-resolute AS base-arm64
ENV POWERSHELL_TELEMETRY_OPTOUT=1
COPY --from=base-amd64 /usr/local/share/powershell/Modules/Pode /usr/local/share/powershell/Modules/Pode

# BuildKit sets TARGETARCH to amd64 or arm64.
FROM base-${TARGETARCH}
LABEL io.hass.type="app" io.hass.arch="aarch64|amd64" io.hass.version="0.14.0"
RUN apt-get update && apt-get install -y --no-install-recommends dnsmasq-base && rm -rf /var/lib/apt/lists/*
COPY app /app
EXPOSE 11000 8099 53/udp 53/tcp 45000-45015/udp
CMD ["pwsh", "-NoProfile", "-File", "/app/server.ps1"]
