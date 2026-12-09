FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    MQTT_ENABLED=1 \
    MQTT_HOST=192.168.232.253 \
    MQTT_PORT=1883 \
    HTTP_PORT=5000

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir --retries 10 --timeout 60 -r requirements.txt

COPY config.py sensors.py mqtt_client.py app.py ./
COPY templates ./templates

RUN useradd --create-home appuser
USER appuser

EXPOSE 5000

HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/health', timeout=2)"

# One worker = one MQTT client; threads serve concurrent HTTP requests.
CMD ["gunicorn", "--workers", "1", "--threads", "4", "--bind", "0.0.0.0:5000", "app:app"]
