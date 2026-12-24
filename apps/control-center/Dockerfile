# Build from the repository root: docker build -f apps/control-center/Dockerfile .
FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends openssl util-linux \
    && rm -rf /var/lib/apt/lists/* && useradd -u 10001 app
COPY apps/control-center/requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt
COPY apps/control-center/app /app/app
# Sensor enrollment and revocation reuse Zakariyae's CA scripts unchanged.
COPY secureiot-data/secure-local/enroll-sensor.sh secureiot-data/secure-local/revoke-sensor.sh secureiot-data/secure-local/init-ca.sh secureiot-data/secure-local/openssl.cnf /app/pki/
USER 10001
WORKDIR /app
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers", "--forwarded-allow-ips", "*"]
