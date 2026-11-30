"""Provision and verify the dedicated Viewer on the secured Grafana instance."""
import base64
import json
import os
import secrets
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

login = "secureiot-viewer"
directory = Path(__file__).resolve().parents[1] / "secure-local/secrets"
password_file = directory / "grafana_viewer_password"


def api(path, user, password, body=None):
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    request = Request("http://127.0.0.1:3001/api/" + path,
                      data=json.dumps(body).encode() if body is not None else None,
                      headers={"Authorization": "Basic " + auth, "Content-Type": "application/json"})
    with urlopen(request, timeout=10) as response:
        return json.load(response)


def main():
    admin = (directory / "grafana_admin_password").read_text().strip()
    try:
        api("users/lookup?loginOrEmail=" + login, "admin", admin)
    except HTTPError as error:
        if error.code != 404:
            raise
        if not password_file.exists():
            with os.fdopen(os.open(password_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
                f.write(secrets.token_urlsafe(32))
        password = password_file.read_text().strip()
        if not password:
            raise SystemExit("Viewer password file is empty.")
        api("admin/users", "admin", admin, {"name": "SecureIoT Viewer", "login": login,
            "email": "secureiot-viewer@example.invalid", "password": password})
    if not password_file.exists():
        raise SystemExit("Viewer login already exists without a matching local credential. Review the account.")
    password = password_file.read_text().strip()
    user = api("user", login, password)
    orgs = api("user/orgs", login, password)
    dashboard = api("dashboards/uid/secureiot-telemetry", login, password)
    if (user.get("login") != login or user.get("isGrafanaAdmin") is not False
            or not orgs or any(org.get("role") != "Viewer" for org in orgs)
            or dashboard["meta"].get("canEdit") is not False):
        raise SystemExit("Viewer permission check failed. Review the Grafana account before using it.")
    print("PASS: secureiot-viewer can open Sensor telemetry; dashboard editing is disabled.")


if __name__ == "__main__":
    main()
