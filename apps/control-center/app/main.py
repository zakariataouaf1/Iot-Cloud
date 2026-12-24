"""SecureIoT Control Center.

One web page to operate and demonstrate the whole platform running on AKS:
live telemetry, the Kubernetes workloads, device identities (enroll / revoke),
attack simulations, Wazuh alerts and InfluxDB backup / restore.

Sign-in goes through Keycloak (OpenID Connect). Realm role `admin` can act,
role `viewer` can only look.
"""
import base64
import datetime as dt
import json
import os
import random
import secrets
import shutil
import ssl
import subprocess
import tempfile
import time
import urllib.parse
from pathlib import Path

import httpx
import paho.mqtt.client as mqtt
from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles
from influxdb_client import InfluxDBClient
from kubernetes import client as k8s, config as k8s_config
from starlette.middleware.sessions import SessionMiddleware

ENV = os.environ.get
PUBLIC_URL = ENV("PUBLIC_URL", "http://localhost:8000").rstrip("/")
KC_PUBLIC = ENV("KEYCLOAK_PUBLIC_URL", PUBLIC_URL + "/auth").rstrip("/")
KC_INTERNAL = ENV("KEYCLOAK_INTERNAL_URL", "http://keycloak.iot-identity.svc.cluster.local:8080/auth").rstrip("/")
REALM = ENV("KEYCLOAK_REALM", "secureiot")
CLIENT_ID = ENV("OIDC_CLIENT_ID", "control-center")
CLIENT_SECRET = ENV("OIDC_CLIENT_SECRET", "")
AUTH_DISABLED = ENV("AUTH_DISABLED") == "1"  # local development only

INFLUX_URL = ENV("INFLUX_URL", "http://influxdb.iot-data.svc.cluster.local:8086")
INFLUX_TOKEN = ENV("INFLUX_TOKEN", "")
INFLUX_ORG = ENV("INFLUX_ORG", "secureiot")
INFLUX_BUCKET = ENV("INFLUX_BUCKET", "iot")

MQTT_HOST = ENV("MQTT_HOST", "mosquitto.iot-edge.svc.cluster.local")
MQTT_PORT = int(ENV("MQTT_PORT", "8883"))
ATTACK_CERTS = Path(ENV("ATTACK_CERT_DIR", "/attack-certs"))

PKI_DIR = Path(ENV("PKI_DIR", "/pki"))
PKI_SCRIPTS = Path(ENV("PKI_SCRIPTS", "/app/pki"))
SENSOR_IMAGE = ENV("SENSOR_IMAGE", "sensor:latest")

WAZUH_URL = ENV("WAZUH_INDEXER_URL", "").rstrip("/")
WAZUH_USER = ENV("WAZUH_INDEXER_USER", "admin")
WAZUH_PASS = ENV("WAZUH_INDEXER_PASSWORD", "")

INFRA = json.loads(ENV("INFRA_JSON", "{}"))
INTERN_PASSWORD = ENV("INTERN_PASSWORD", "")  # decoy account used by the brute-force demo

NS_DEVICES, NS_EDGE, NS_DATA = "iot-devices", "iot-edge", "iot-data"
NAMESPACES = ["iot-edge", "iot-data", "iot-identity", "iot-apps", "iot-devices", "iot-security"]
SCALABLE = {("iot-data", "telegraf")}  # shared MQTT subscription: replicas split the load

app = FastAPI(title="SecureIoT Control Center", docs_url=None, redoc_url=None)
app.add_middleware(
    SessionMiddleware,
    secret_key=ENV("SESSION_SECRET") or secrets.token_hex(32),
    https_only=PUBLIC_URL.startswith("https"),
    same_site="lax",
    max_age=8 * 3600,
)
STATIC = Path(__file__).parent / "static"
app.mount("/static", StaticFiles(directory=STATIC), name="static")

try:
    k8s_config.load_incluster_config()
except k8s_config.ConfigException:
    k8s_config.load_kube_config()
core, apps_api, batch = k8s.CoreV1Api(), k8s.AppsV1Api(), k8s.BatchV1Api()

ACTIVITY: list[dict] = []  # actions done through this UI (shown in the event feed)


def record(user: str, action: str, ok: bool = True):
    ACTIVITY.insert(0, {"time": now_iso(), "user": user, "action": action, "ok": ok})
    del ACTIVITY[50:]


def now_iso():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds")


# --------------------------------------------------------------------------- auth
def oidc_url(path: str, internal: bool) -> str:
    base = KC_INTERNAL if internal else KC_PUBLIC
    return f"{base}/realms/{REALM}/protocol/openid-connect/{path}"


def jwt_claims(token: str) -> dict:
    payload = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))


def current_user(request: Request) -> dict:
    if AUTH_DISABLED:
        return {"name": "local-dev", "roles": ["admin"]}
    user = request.session.get("user")
    if not user:
        raise HTTPException(401, "Sign in required")
    return user


def admin_user(user: dict = Depends(current_user)) -> dict:
    if "admin" not in user["roles"]:
        raise HTTPException(403, "This action needs the 'admin' role in Keycloak")
    return user


@app.get("/login")
def login(request: Request):
    state = secrets.token_urlsafe(16)
    request.session["oauth_state"] = state
    query = urllib.parse.urlencode({
        "client_id": CLIENT_ID, "response_type": "code", "scope": "openid profile",
        "redirect_uri": f"{PUBLIC_URL}/callback", "state": state,
    })
    return RedirectResponse(f"{oidc_url('auth', internal=False)}?{query}")


@app.get("/callback")
def callback(request: Request, code: str = "", state: str = ""):
    if not code or state != request.session.pop("oauth_state", None):
        raise HTTPException(400, "Invalid login state")
    # The ID token is received directly from Keycloak's token endpoint over
    # the private cluster network, with our client secret.
    r = httpx.post(oidc_url("token", internal=True), data={
        "grant_type": "authorization_code", "code": code,
        "redirect_uri": f"{PUBLIC_URL}/callback",
        "client_id": CLIENT_ID, "client_secret": CLIENT_SECRET,
    }, timeout=10)
    if r.status_code != 200:
        raise HTTPException(401, f"Keycloak refused the code: {r.text[:200]}")
    tokens = r.json()
    claims = jwt_claims(tokens["id_token"])
    request.session["user"] = {
        "name": claims.get("preferred_username", "?"),
        "roles": [x for x in claims.get("roles", []) if x in ("admin", "viewer")],
    }
    return RedirectResponse("/")


@app.get("/logout")
def logout(request: Request):
    request.session.clear()
    query = urllib.parse.urlencode({"client_id": CLIENT_ID, "post_logout_redirect_uri": PUBLIC_URL + "/"})
    return RedirectResponse(f"{oidc_url('logout', internal=False)}?{query}")


@app.get("/")
def index(request: Request):
    # Same URL, two pages depending on the session: never let the browser cache it.
    page = "index.html" if AUTH_DISABLED or request.session.get("user") else "login.html"
    return FileResponse(STATIC / page, headers={"Cache-Control": "no-store"})


@app.get("/healthz")
def healthz():
    return {"ok": True}


@app.get("/api/me")
def me(user: dict = Depends(current_user)):
    return {**user, "grafana": PUBLIC_URL + "/grafana/", "keycloak": KC_PUBLIC + f"/realms/{REALM}/account/"}


# --------------------------------------------------------------------- kubernetes
def pod_status(p) -> str:
    if p.metadata.deletion_timestamp:
        return "Terminating"
    for cs in p.status.container_statuses or []:
        if cs.state.waiting and cs.state.waiting.reason:
            return cs.state.waiting.reason
    if p.status.phase == "Running" and not all(cs.ready for cs in p.status.container_statuses or []):
        return "Starting"
    return p.status.phase


def age(ts) -> str:
    if not ts:
        return ""
    s = int((dt.datetime.now(dt.timezone.utc) - ts).total_seconds())
    return f"{s}s" if s < 120 else f"{s // 60}m" if s < 7200 else f"{s // 3600}h"


@app.get("/api/cluster")
def cluster(user: dict = Depends(current_user)):
    nodes = [{
        "name": n.metadata.name,
        "size": n.metadata.labels.get("node.kubernetes.io/instance-type", ""),
        "version": n.status.node_info.kubelet_version,
        "ready": any(c.type == "Ready" and c.status == "True" for c in n.status.conditions),
        "cpu": n.status.capacity.get("cpu"), "memory": n.status.capacity.get("memory"),
    } for n in core.list_node().items]
    workloads, pods = [], []
    for ns in NAMESPACES:
        for d in apps_api.list_namespaced_deployment(ns).items:
            workloads.append({"ns": ns, "kind": "Deployment", "name": d.metadata.name,
                              "ready": d.status.ready_replicas or 0, "desired": d.spec.replicas,
                              "scalable": (ns, d.metadata.name) in SCALABLE})
        for s in apps_api.list_namespaced_stateful_set(ns).items:
            workloads.append({"ns": ns, "kind": "StatefulSet", "name": s.metadata.name,
                              "ready": s.status.ready_replicas or 0, "desired": s.spec.replicas, "scalable": False})
        for ds in apps_api.list_namespaced_daemon_set(ns).items:
            workloads.append({"ns": ns, "kind": "DaemonSet", "name": ds.metadata.name,
                              "ready": ds.status.number_ready or 0, "desired": ds.status.desired_number_scheduled,
                              "scalable": False})
        for p in core.list_namespaced_pod(ns).items:
            if p.metadata.owner_references and p.metadata.owner_references[0].kind == "Job":
                continue
            pods.append({"ns": ns, "name": p.metadata.name, "status": pod_status(p),
                         "node": (p.spec.node_name or "").split("-")[-1], "ip": p.status.pod_ip,
                         "restarts": sum(cs.restart_count for cs in p.status.container_statuses or []),
                         "age": age(p.metadata.creation_timestamp),
                         "app": (p.metadata.labels or {}).get("app", "")})
    return {"nodes": nodes, "workloads": workloads, "pods": pods}


@app.get("/api/events")
def events(user: dict = Depends(current_user)):
    out = []
    for ns in NAMESPACES:
        for e in core.list_namespaced_event(ns).items:
            ts = e.last_timestamp or e.event_time or e.metadata.creation_timestamp
            out.append({"time": ts.isoformat() if ts else "", "ns": ns, "type": e.type, "reason": e.reason,
                        "object": f"{e.involved_object.kind}/{e.involved_object.name}",
                        "message": (e.message or "")[:180]})
    out.sort(key=lambda x: x["time"], reverse=True)
    return {"events": out[:40], "activity": ACTIVITY[:20]}


@app.post("/api/pods/{ns}/{name}/kill")
def kill_pod(ns: str, name: str, user: dict = Depends(admin_user)):
    if ns not in NAMESPACES or name.startswith("control-center"):
        raise HTTPException(400, "Not allowed for this pod")
    core.delete_namespaced_pod(name, ns, grace_period_seconds=0)
    record(user["name"], f"Killed pod {ns}/{name} - Kubernetes will recreate it")
    return {"ok": True}


@app.post("/api/scale/{ns}/{name}/{replicas}")
def scale(ns: str, name: str, replicas: int, user: dict = Depends(admin_user)):
    if (ns, name) not in SCALABLE or not 1 <= replicas <= 4:
        raise HTTPException(400, "Scaling is allowed for telegraf only, 1 to 4 replicas")
    apps_api.patch_namespaced_deployment_scale(name, ns, {"spec": {"replicas": replicas}})
    record(user["name"], f"Scaled {ns}/{name} to {replicas} replicas")
    return {"ok": True}


# ---------------------------------------------------------------------- telemetry
def influx():
    return InfluxDBClient(url=INFLUX_URL, token=INFLUX_TOKEN, org=INFLUX_ORG, timeout=8000)


@app.get("/api/telemetry")
def telemetry(minutes: int = 10, user: dict = Depends(current_user)):
    minutes = max(1, min(minutes, 180))
    series, latest = {}, {}
    with influx() as c:
        q = c.query_api()
        for t in q.query(f'''from(bucket:"{INFLUX_BUCKET}") |> range(start:-{minutes}m)
            |> filter(fn:(r)=> r._measurement=="telemetry" and r._field=="temperature")
            |> aggregateWindow(every:10s, fn:mean, createEmpty:false)'''):
            for r in t.records:
                series.setdefault(r.values["device"], []).append([r.get_time().isoformat(), round(r.get_value(), 2)])
        for t in q.query(f'''from(bucket:"{INFLUX_BUCKET}") |> range(start:-1h)
            |> filter(fn:(r)=> r._measurement=="telemetry") |> last()'''):
            for r in t.records:
                d = latest.setdefault(r.values["device"], {})
                d[r.get_field()] = r.get_value()
                d["time"] = r.get_time().isoformat()
    cutoff = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=1)
    active = [d for d, v in latest.items() if dt.datetime.fromisoformat(v["time"]) > cutoff]
    return {"series": series, "latest": latest, "active": sorted(active)}


# ------------------------------------------------------------------------ devices
def pki_run(*args: str) -> str:
    r = subprocess.run([str(PKI_DIR / args[0]), *args[1:]], capture_output=True, text=True, timeout=60)
    out = (r.stdout + r.stderr).strip()
    if r.returncode != 0:
        raise HTTPException(400, out.splitlines()[-1] if out else "PKI command failed")
    return out


def pki_bootstrap():
    """Copy Zakariyae's scripts next to the CA state kept on the persistent volume."""
    if not (PKI_DIR / "certs" / "ca.crt").exists():
        return
    for f in PKI_SCRIPTS.iterdir():
        shutil.copy(f, PKI_DIR / f.name)
        (PKI_DIR / f.name).chmod(0o755)
    if not (PKI_DIR / "certs" / "ca-db" / "index.txt").exists():
        print(pki_run("init-ca.sh"), flush=True)


def cert_status() -> dict:
    """Read the CA database: V = valid, R = revoked."""
    out, index = {}, PKI_DIR / "certs" / "ca-db" / "index.txt"
    if index.exists():
        for line in index.read_text().splitlines():
            f = line.split("\t")
            if len(f) >= 6 and f[5].startswith("/CN="):
                out[f[5][4:]] = {"V": "valid", "R": "revoked", "E": "expired"}.get(f[0], f[0])
    return out


def sensor_manifest(dev: str):
    labels = {"app": "sensor", "device": dev}
    return k8s.V1Deployment(
        metadata=k8s.V1ObjectMeta(name=f"sensor-{dev}", namespace=NS_DEVICES, labels=labels),
        spec=k8s.V1DeploymentSpec(
            replicas=1, selector=k8s.V1LabelSelector(match_labels=labels),
            template=k8s.V1PodTemplateSpec(
                metadata=k8s.V1ObjectMeta(labels=labels),
                spec=k8s.V1PodSpec(
                    automount_service_account_token=False,
                    security_context=k8s.V1PodSecurityContext(run_as_non_root=True, run_as_user=10001,
                                                             seccomp_profile=k8s.V1SeccompProfile(type="RuntimeDefault")),
                    containers=[k8s.V1Container(
                        name="sensor", image=SENSOR_IMAGE,
                        env=[k8s.V1EnvVar(name="DEVICE_ID", value=dev)],
                        resources=k8s.V1ResourceRequirements(requests={"cpu": "10m", "memory": "32Mi"},
                                                             limits={"cpu": "100m", "memory": "64Mi"}),
                        security_context=k8s.V1SecurityContext(allow_privilege_escalation=False,
                                                               read_only_root_filesystem=True,
                                                               capabilities=k8s.V1Capabilities(drop=["ALL"])),
                        volume_mounts=[k8s.V1VolumeMount(name="cert", mount_path="/certs", read_only=True)])],
                    volumes=[k8s.V1Volume(name="cert", secret=k8s.V1SecretVolumeSource(secret_name=f"sensor-{dev}"))]))))


@app.get("/api/devices")
def devices(user: dict = Depends(current_user)):
    status = cert_status()
    deps = {d.metadata.labels.get("device"): d for d in
            apps_api.list_namespaced_deployment(NS_DEVICES, label_selector="app=sensor").items}
    ids = sorted({*deps, *(k for k in status if k.startswith("s"))})
    return {"devices": [{"id": i, "cert": status.get(i, "unknown"), "deployed": i in deps,
                         "ready": bool(deps[i].status.ready_replicas) if i in deps else False} for i in ids]}


@app.post("/api/devices/{dev}")
def enroll(dev: str, user: dict = Depends(admin_user)):
    work = Path(tempfile.mkdtemp())
    try:
        # Device side: the key pair is generated "on the device"; only the CSR goes to the CA.
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", work / "key.pem",
                        "-out", work / "req.csr", "-subj", f"/CN={dev}"], check=True, capture_output=True)
        out = pki_run("enroll-sensor.sh", dev, str(work / "req.csr"))
        data = {"ca.crt": (PKI_DIR / "certs/ca.crt").read_text(),
                "tls.crt": (PKI_DIR / f"certs/{dev}.crt").read_text(),
                "tls.key": (work / "key.pem").read_text()}
    finally:
        shutil.rmtree(work, ignore_errors=True)
    core.create_namespaced_secret(NS_DEVICES, k8s.V1Secret(
        metadata=k8s.V1ObjectMeta(name=f"sensor-{dev}", labels={"app": "sensor", "device": dev}), string_data=data))
    apps_api.create_namespaced_deployment(NS_DEVICES, sensor_manifest(dev))
    record(user["name"], f"Enrolled sensor {dev}: certificate signed by the SecureIoT CA, pod deployed")
    return {"ok": True, "output": out}


def publish_crl():
    crl = (PKI_DIR / "certs/ca.crl").read_text()
    core.patch_namespaced_secret("mosquitto-crl", NS_EDGE, {"stringData": {"ca.crl": crl}})
    stamp = {"spec": {"template": {"metadata": {"annotations": {"secureiot/crl-updated": now_iso()}}}}}
    apps_api.patch_namespaced_deployment("mosquitto", NS_EDGE, stamp)


@app.post("/api/devices/{dev}/revoke")
def revoke(dev: str, user: dict = Depends(admin_user)):
    out = pki_run("revoke-sensor.sh", dev)
    publish_crl()
    record(user["name"], f"Revoked {dev}: new CRL pushed to Mosquitto (rolling restart)")
    return {"ok": True, "output": out}


@app.delete("/api/devices/{dev}")
def remove(dev: str, user: dict = Depends(admin_user)):
    if cert_status().get(dev) == "valid":
        raise HTTPException(400, "Revoke the certificate before removing the device")
    for fn in (lambda: apps_api.delete_namespaced_deployment(f"sensor-{dev}", NS_DEVICES),
               lambda: core.delete_namespaced_secret(f"sensor-{dev}", NS_DEVICES)):
        try:
            fn()
        except k8s.ApiException as e:
            if e.status != 404:
                raise
    record(user["name"], f"Removed device {dev} (pod and secret deleted)")
    return {"ok": True}


# ------------------------------------------------------------------------ attacks
def mqtt_try(cert: str | None, ca: str = "ca.crt", publish: tuple | None = None) -> dict:
    """Open a TLS MQTT session the way an attacker would and report what the broker did."""
    result = {"connected": False, "detail": ""}
    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"attacker-{random.randint(1000, 9999)}",
                    protocol=mqtt.MQTTv5)
    ctx = ssl.create_default_context(cafile=str(ATTACK_CERTS / ca))
    ctx.check_hostname = False
    if cert:
        ctx.load_cert_chain(str(ATTACK_CERTS / f"{cert}.crt"), str(ATTACK_CERTS / f"{cert}.key"))
    c.tls_set_context(ctx)
    try:
        c.connect(MQTT_HOST, MQTT_PORT, keepalive=10)
        c.loop_start()
        for _ in range(30):
            if c.is_connected():
                break
            time.sleep(0.1)
        result["connected"] = c.is_connected()
        if result["connected"] and publish:
            acks = {}
            c.on_publish = lambda cl, ud, mid, rc, props: acks.setdefault("rc", rc)
            c.publish(*publish, qos=1).wait_for_publish(5)
            time.sleep(0.5)
            result["detail"] = f"broker answered: {acks.get('rc', 'no ack')}"
        elif not result["connected"]:
            result["detail"] = "TLS session closed by the broker"
        c.loop_stop()
        c.disconnect()
    except (ssl.SSLError, OSError) as e:
        result["detail"] = f"{type(e).__name__}: {e}"
    return result


@app.post("/api/attack/{kind}")
def attack(kind: str, user: dict = Depends(admin_user)):
    if kind == "rogue-device":
        r = mqtt_try("pirate")
        verdict = "BLOCKED" if not r["connected"] else "NOT BLOCKED"
        text = f"Device with a certificate signed by an unknown CA tried to connect: {verdict}. {r['detail']}"
    elif kind == "no-certificate":
        r = mqtt_try(None)
        verdict = "BLOCKED" if not r["connected"] else "NOT BLOCKED"
        text = f"Client without any certificate tried to connect: {verdict}. {r['detail']}"
    elif kind == "topic-spoofing":
        r = mqtt_try("s01", publish=("sensors/s02/telemetry", json.dumps({"temperature": 99.9, "humidity": 1, "battery": 1})))
        blocked = "Not authorized" in r["detail"] or "135" in r["detail"]
        verdict = "BLOCKED" if blocked else "CHECK"
        text = (f"Sensor s01 (valid certificate) tried to publish a fake 99.9 °C reading as s02: {verdict}. "
                f"{r['detail']} - the ACL ties each certificate to its own topic.")
    elif kind == "brute-force":
        def try_login(password):
            r = httpx.post(oidc_url("token", internal=True), data={
                "grant_type": "password", "client_id": "demo-cli", "username": "intern-demo",
                "password": password}, timeout=10)
            return r.status_code == 200
        wrong = sum(not try_login(f"guess-{i}-{secrets.token_hex(2)}") for i in range(8))
        # Proof of the lock: Keycloak now refuses even the CORRECT password.
        locked = bool(INTERN_PASSWORD) and not try_login(INTERN_PASSWORD)
        verdict = "BLOCKED" if locked else "CHECK"
        text = (f"{wrong} wrong passwords sent to Keycloak for user 'intern-demo', then the correct one: "
                + ("refused too, the account is locked by brute-force protection (unlocks after 1-2 min)."
                   if locked else "accepted - brute-force protection did not trigger."))
    else:
        raise HTTPException(404, "Unknown attack")
    record(user["name"], f"Attack simulation '{kind}': {verdict}", ok=verdict == "BLOCKED")
    return {"verdict": verdict, "text": text, "time": now_iso()}


@app.get("/api/alerts")
def alerts(user: dict = Depends(current_user)):
    if not WAZUH_URL:
        return {"available": False, "alerts": []}
    query = {"size": 100, "sort": [{"timestamp": "desc"}],
             "query": {"bool": {"filter": [{"terms": {"rule.groups": ["secureiot"]}},
                                           {"range": {"timestamp": {"gte": "now-24h"}}}]}}}
    try:
        r = httpx.post(f"{WAZUH_URL}/wazuh-alerts-*/_search", json=query, auth=(WAZUH_USER, WAZUH_PASS),
                       verify=False, timeout=8)
        r.raise_for_status()
    except httpx.HTTPError as e:
        return {"available": False, "error": str(e)[:200], "alerts": []}
    out = []
    for h in r.json()["hits"]["hits"]:
        s = h["_source"]
        out.append({"time": s.get("timestamp"), "level": s["rule"]["level"], "id": s["rule"]["id"],
                    "description": s["rule"]["description"], "agent": s.get("agent", {}).get("name"),
                    "log": (s.get("full_log") or "")[-220:]})
    return {"available": True, "alerts": out}


# -------------------------------------------------------------------- backups
def job_from(template: str, prefix: str) -> str:
    cj = batch.read_namespaced_cron_job(template, NS_DATA)
    name = f"{prefix}-{dt.datetime.now(dt.timezone.utc).strftime('%H%M%S')}"
    batch.create_namespaced_job(NS_DATA, k8s.V1Job(
        metadata=k8s.V1ObjectMeta(name=name, labels={"app": prefix}),
        spec=cj.spec.job_template.spec))
    return name


@app.post("/api/backup")
def backup(user: dict = Depends(admin_user)):
    name = job_from("influx-backup", "backup")
    record(user["name"], f"Started InfluxDB hot backup (job {name})")
    return {"job": name}


@app.post("/api/restore-test")
def restore_test(user: dict = Depends(admin_user)):
    name = job_from("influx-restore-test", "restore")
    record(user["name"], f"Started restore test into a fresh empty InfluxDB (job {name})")
    return {"job": name}


@app.get("/api/jobs")
def jobs(user: dict = Depends(current_user)):
    out = []
    for j in batch.list_namespaced_job(NS_DATA).items:
        state = "Succeeded" if j.status.succeeded else "Failed" if j.status.failed else "Running"
        log = ""
        pods = core.list_namespaced_pod(NS_DATA, label_selector=f"job-name={j.metadata.name}").items
        if pods:
            try:
                log = core.read_namespaced_pod_log(pods[-1].metadata.name, NS_DATA, tail_lines=12)
            except k8s.ApiException:
                log = ""
        out.append({"name": j.metadata.name, "state": state, "started": j.status.start_time.isoformat()
                    if j.status.start_time else "", "log": log})
    out.sort(key=lambda x: x["started"], reverse=True)
    return {"jobs": out[:8]}


# ------------------------------------------------------------------------ infra
@app.get("/api/infra")
def infra(user: dict = Depends(current_user)):
    return INFRA


@app.exception_handler(k8s.ApiException)
def k8s_error(request: Request, e: k8s.ApiException):
    try:
        msg = json.loads(e.body).get("message", e.reason)
    except (TypeError, ValueError):
        msg = e.reason
    return JSONResponse({"detail": f"Kubernetes: {msg}"}, status_code=400)


pki_bootstrap()
