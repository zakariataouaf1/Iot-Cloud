"""Demonstrate device authentication and verify fresh readings through Grafana."""
import argparse
import base64
import json
import socket
import ssl
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from urllib.request import Request, urlopen

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--runtime", type=Path, default=root / "secure-local")
parser.add_argument("--mqtt-port", type=int, default=8883)
parser.add_argument("--grafana-port", type=int, default=3001)
parser.add_argument("--viewer", action="store_true", help="query Grafana as the read-only demo account")
args = parser.parse_args()
certs = args.runtime / "certs"
user, credential = ("secureiot-viewer", "grafana_viewer_password") if args.viewer else ("admin", "grafana_admin_password")
password = (args.runtime / "secrets" / credential).read_text().strip()
auth = base64.b64encode(f"{user}:{password}".encode()).decode()


def grafana(path, body=None):
    request = Request(f"http://127.0.0.1:{args.grafana_port}/api/" + path,
                      data=json.dumps(body).encode() if body else None,
                      headers={"Authorization": "Basic " + auth, "Content-Type": "application/json"})
    with urlopen(request, timeout=8) as response:
        return json.load(response)


def values(query):
    target = {"refId": "A", "query": query, "datasource": {"uid": "secureiot-influx", "type": "influxdb"},
              "intervalMs": 1000, "maxDataPoints": 100}
    result = grafana("ds/query", {"from": "now-5m", "to": "now", "queries": [target]})["results"]["A"]
    if result.get("error"):
        raise RuntimeError(result["error"])
    return [v for frame in result.get("frames", [])
            for field, column in zip(frame["schema"]["fields"], frame["data"]["values"])
            if field["type"] == "number" for v in column]


def handshake(context):
    with socket.create_connection(("127.0.0.1", args.mqtt_port), timeout=5) as connection:
        with context.wrap_socket(connection, server_hostname="localhost"):
            pass


# Provisioning is asynchronous when the dashboard changes on a running VM.
definition = json.loads((root / "common/grafana/dashboards/telemetry.json").read_text())
expected = next(p for p in definition["panels"] if p["title"] == "Active sensors (last 5 minutes)")
for attempt in range(30):
    dashboard = grafana("dashboards/uid/secureiot-telemetry")["dashboard"]
    panel = next((p for p in dashboard["panels"] if p["id"] == expected["id"]), None)
    if panel and panel["targets"][0]["query"] == expected["targets"][0]["query"]:
        break
    time.sleep(1)
else:
    sys.exit("Grafana has not provisioned the updated active-sensor query.")

# TLS 1.2 reports a missing client certificate during the handshake itself.
context = ssl.create_default_context(cafile=str(certs / "ca.crt"))
context.maximum_version = ssl.TLSVersion.TLSv1_2
try:
    handshake(context)
except ssl.SSLError as exc:
    if exc.reason not in {"SSLV3_ALERT_HANDSHAKE_FAILURE", "TLSV13_ALERT_CERTIFICATE_REQUIRED",
                          "TLSV1_ALERT_ACCESS_DENIED", "SSLV3_ALERT_BAD_CERTIFICATE"}:
        raise
    rejection = exc.reason
else:
    sys.exit("FAIL: broker completed a handshake without a client certificate.")
context.load_cert_chain(certs / "s01.crt", certs / "s01.key")
handshake(context)
print(f"PASS: broker rejected the client without a certificate ({rejection}) and accepted s01.", flush=True)

start = datetime.now(timezone.utc).isoformat()
for device in ("s01", "s02", "s03"):
    subprocess.run([sys.executable, str(root / "tools/publish-test.py"), "--port", str(args.mqtt_port),
                    "--devices", device, "--count", "3", "--interval", "1",
                    "--ca", str(certs / "ca.crt"), "--cert", str(certs / f"{device}.crt"),
                    "--key", str(certs / f"{device}.key")], check=True)
    query = (f'from(bucket:"iot") |> range(start:time(v:"{start}")) '
             f'|> filter(fn:(r) => r._measurement == "telemetry" and r.device == "{device}" '
             'and r._field == "temperature") |> group() |> count()')
    for attempt in range(15):
        if any(n >= 3 for n in values(query)):
            break
        time.sleep(1)
    else:
        sys.exit(f"FAIL: Grafana did not return three fresh temperature readings for {device}.")
    print(f"PASS: Grafana confirmed fresh telemetry for {device}.", flush=True)

counts = values(panel["targets"][0]["query"])
if len(counts) != 1 or counts[0] < 3:
    sys.exit(f"FAIL: unexpected active sensor count: {counts}")
print(f"PASS: {counts[0]} active sensors in the last five minutes. Run started at {start}.")
