#!/usr/bin/env python3
"""SecureIoT simulated sensor.

One process = one device. It authenticates to Mosquitto with its own X.509
certificate (mTLS) and publishes JSON telemetry on sensors/<id>/telemetry.
If the broker refuses the certificate (revoked, unknown CA...) it logs the
refusal and retries, so the effect of a revocation is visible in the pod logs.
"""
import json
import os
import random
import ssl
import sys
import time

import paho.mqtt.client as mqtt

DEVICE = os.environ["DEVICE_ID"]
HOST = os.environ.get("MQTT_HOST", "mosquitto.iot-edge.svc.cluster.local")
PORT = int(os.environ.get("MQTT_PORT", "8883"))
INTERVAL = float(os.environ.get("INTERVAL", "5"))
CERTS = os.environ.get("CERT_DIR", "/certs")


def log(msg):
    print(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} [{DEVICE}] {msg}", flush=True)


state = {"temperature": 21.0 + random.random() * 4, "humidity": 45.0 + random.random() * 10, "battery": 100.0}
connected = False


def on_connect(client, userdata, flags, rc, props):
    global connected
    connected = not rc.is_failure
    log(f"CONNECTED to {HOST}:{PORT}" if connected else f"REFUSED by broker: {rc}")


def on_disconnect(client, userdata, flags, rc, props):
    global connected
    if connected:
        log(f"DISCONNECTED ({rc}) - reconnecting")
    else:
        log("REFUSED by broker during TLS handshake (certificate revoked or not trusted)")
    connected = False


def on_connect_fail(client, userdata):
    log("REFUSED: TLS handshake failed (certificate rejected or broker unreachable)")


def new_client():
    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"{DEVICE}-{random.randint(1000, 9999)}")
    ctx = ssl.create_default_context(ssl.Purpose.SERVER_AUTH, cafile=f"{CERTS}/ca.crt")
    ctx.load_cert_chain(f"{CERTS}/tls.crt", f"{CERTS}/tls.key")
    c.tls_set_context(ctx)
    c.on_connect = on_connect
    c.on_disconnect = on_disconnect
    c.on_connect_fail = on_connect_fail
    c.reconnect_delay_set(2, 60)  # exponential backoff: a revoked device does not hammer the broker
    return c


def main():
    client = new_client()
    while True:
        try:
            client.connect(HOST, PORT, keepalive=30)
            break
        except (ssl.SSLError, OSError) as e:
            log(f"REFUSED (TLS): {e}")
            time.sleep(10)
    client.loop_start()
    while True:
        s = state
        s["temperature"] = round(min(35, max(12, s["temperature"] + random.uniform(-0.4, 0.4))), 2)
        s["humidity"] = round(min(90, max(20, s["humidity"] + random.uniform(-1, 1))), 1)
        s["battery"] = round(max(0, s["battery"] - 0.02), 2)
        if connected:
            client.publish(f"sensors/{DEVICE}/telemetry", json.dumps(s), qos=1)
        time.sleep(INTERVAL)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
