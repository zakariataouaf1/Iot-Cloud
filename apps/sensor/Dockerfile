FROM python:3.12-slim
RUN pip install --no-cache-dir "paho-mqtt>=2,<3" && useradd -u 10001 sensor
COPY sensor.py /app/sensor.py
USER 10001
ENTRYPOINT ["python", "-u", "/app/sensor.py"]
