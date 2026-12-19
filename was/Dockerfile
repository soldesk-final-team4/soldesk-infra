FROM python:3.12-slim

WORKDIR /app

# RDS TLS 인증서 설치
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && python -c "import urllib.request; urllib.request.urlretrieve('https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem', '/etc/ssl/certs/rds-global-bundle.pem')" \
    && chmod 644 /etc/ssl/certs/rds-global-bundle.pem \
    && rm -rf /var/lib/apt/lists/*

COPY requirements.txt .

RUN pip install --no-cache-dir -r requirements.txt \
    && useradd -r -u 10001 appuser \
    && mkdir -p /app/media \
    && chown appuser:appuser /app/media

COPY app.py dr_replication.py storage.py db_config.py notifications.py ./

USER appuser

EXPOSE 8000

CMD ["gunicorn", "--bind", "0.0.0.0:8000", "--workers", "2", "--timeout", "120", "--access-logfile", "-", "app:app"]