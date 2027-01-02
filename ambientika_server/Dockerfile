# Python, the app files, and dnsmasq for the optional DNS server.
FROM python:3.15-alpine
LABEL io.hass.type="app" io.hass.arch="aarch64|amd64" io.hass.version="1.0.0"
RUN apk add --no-cache dnsmasq tzdata
COPY requirements.txt /
# Only ready-made packages: nothing is compiled on the device of the user.
RUN pip install --no-cache-dir --only-binary :all: --root-user-action ignore -r /requirements.txt
COPY app /app
WORKDIR /app
ENV PYTHONDONTWRITEBYTECODE=1
EXPOSE 11000 8099 53/udp 53/tcp 45000-45015/udp
CMD ["python", "-m", "ambientika"]
