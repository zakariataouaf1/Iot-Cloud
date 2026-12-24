"use strict";
const $ = (id) => document.getElementById(id);
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const ago = (iso) => { if (!iso) return ""; const s = Math.round((Date.now() - new Date(iso)) / 1000); return s < 90 ? s + "s ago" : Math.round(s / 60) + "m ago"; };
const hhmmss = (iso) => iso ? new Date(iso).toLocaleTimeString() : "";
const COLORS = ["#4f8cff", "#2ecc8f", "#f5b041", "#a77bff", "#ff7aa8", "#3fd0e0", "#ff5c6c", "#c3e64f"];
let tab = "overview", chart = null, me = null, cluster = null, telem = null;

async function api(path, opts = {}) {
  const r = await fetch(path, opts);
  if (r.status === 401) { location.href = "/"; throw new Error("signed out"); }
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(body.detail || r.statusText);
  return body;
}
const post = (path, method = "POST") => api(path, { method });
function toast(msg, bad) {
  const t = $("toast"); t.textContent = msg; t.style.borderColor = bad ? "var(--bad)" : "var(--accent)";
  t.style.display = "block"; clearTimeout(toast.h); toast.h = setTimeout(() => (t.style.display = "none"), 5000);
}
async function act(fn, okMsg) {
  try { const r = await fn(); if (okMsg) toast(okMsg); refresh(); return r; } catch (e) { toast(e.message, true); }
}

document.querySelectorAll("#tabs button").forEach((b) => b.onclick = () => {
  document.querySelectorAll("#tabs button").forEach((x) => x.classList.toggle("on", x === b));
  document.querySelectorAll("main section").forEach((s) => s.classList.toggle("on", s.id === b.dataset.tab));
  tab = b.dataset.tab;
  if (tab === "security") renderAlerts();
  refresh();
});

// ------------------------------------------------------------------ overview
function drawChart(series) {
  const datasets = Object.keys(series).sort().map((d, i) => ({
    label: d, data: series[d].map(([t, v]) => ({ x: t, y: v })), borderColor: COLORS[i % COLORS.length],
    backgroundColor: COLORS[i % COLORS.length], borderWidth: 2, pointRadius: 0, tension: .3,
  }));
  if (!chart) {
    chart = new Chart($("chart"), {
      type: "line", data: { datasets },
      options: {
        animation: false, maintainAspectRatio: false, interaction: { mode: "nearest", intersect: false },
        scales: { x: { type: "time", time: { unit: "minute" }, ticks: { color: "#8d9ab8" }, grid: { color: "#1c2642" } },
                  y: { ticks: { color: "#8d9ab8" }, grid: { color: "#1c2642" }, title: { display: true, text: "°C", color: "#8d9ab8" } } },
        plugins: { legend: { labels: { color: "#e6ebf5", boxWidth: 12 } } },
      },
    });
  } else { chart.data.datasets = datasets; chart.update(); }
}

function setNode(id, ok, sub) {
  const n = $("n-" + id); if (!n) return;
  n.classList.toggle("ok", ok === true); n.classList.toggle("bad", ok === false);
  let tag = n.querySelector(".st"); if (!tag) { tag = document.createElement("div"); tag.className = "st small"; n.appendChild(tag); }
  tag.innerHTML = `<span class="dot ${ok ? "ok" : ok === false ? "bad" : ""}"></span>${esc(sub)}`;
}

function renderOverview() {
  if (telem) {
    $("k-active").textContent = telem.active.length;
    drawChart(telem.series);
    $("latest").innerHTML = Object.keys(telem.latest).sort().map((d) => {
      const v = telem.latest[d], live = telem.active.includes(d);
      return `<tr><td><span class="dot ${live ? "ok" : "bad"}"></span>${esc(d)}</td><td>${(+v.temperature || 0).toFixed(1)}</td>
        <td>${(+v.humidity || 0).toFixed(0)}%</td><td>${(+v.battery || 0).toFixed(0)}%</td><td class="muted small">${ago(v.time)}</td></tr>`;
    }).join("");
  }
  if (cluster) {
    $("k-pods").textContent = cluster.pods.filter((p) => p.status === "Running").length;
    $("k-nodes").textContent = `${cluster.nodes.filter((n) => n.ready).length}/${cluster.nodes.length}`;
    const byApp = (a) => cluster.pods.filter((p) => p.app === a || p.name.startsWith(a));
    for (const a of ["mosquitto", "telegraf", "influxdb", "grafana", "keycloak", "fluent-bit", "control-center"]) {
      const ps = byApp(a), run = ps.filter((p) => p.status === "Running").length;
      setNode(a, ps.length ? run === ps.length : false, ps.length ? `${run}/${ps.length} pod(s) running` : "no pod");
    }
    setNode("traefik", location.protocol === "https:", "HTTPS 443 + MQTT 8883 passthrough");
    const s = cluster.pods.filter((p) => p.app === "sensor"), sr = s.filter((p) => p.status === "Running").length;
    setNode("sensor", sr > 0, `${sr} sensor pod(s) · ${telem ? telem.active.length : "?"} publishing`);
  }
}

// ------------------------------------------------------------------ kubernetes
function statusPill(s) {
  const cls = s === "Running" || s === "Succeeded" ? "ok" : /Err|Crash|Fail|BackOff/.test(s) ? "bad" : "warn";
  return `<span class="pill ${cls}">${esc(s)}</span>`;
}
function renderK8s() {
  if (!cluster) return;
  $("workloads").innerHTML = cluster.workloads.map((w) => `<tr><td class="muted">${esc(w.ns)}</td><td class="small">${esc(w.kind)}</td>
    <td><b>${esc(w.name)}</b></td><td><span class="dot ${w.ready >= w.desired ? "ok" : "warn"}"></span>${w.ready}/${w.desired}</td>
    <td class="admin-only">${w.scalable ? `<button class="btn sm" onclick="scale('${w.ns}','${w.name}',${w.desired - 1})" ${w.desired <= 1 ? "disabled" : ""}>−</button>
      <button class="btn sm" onclick="scale('${w.ns}','${w.name}',${w.desired + 1})" ${w.desired >= 4 ? "disabled" : ""}>+</button>` : ""}</td></tr>`).join("");
  $("nodes").innerHTML = cluster.nodes.map((n) => `<tr><td><span class="dot ${n.ready ? "ok" : "bad"}"></span>${esc(n.name)}</td>
    <td class="small muted">${esc(n.size)} · ${esc(n.cpu)} vCPU · ${esc(n.version)}</td></tr>`).join("");
  $("pods").innerHTML = cluster.pods.map((p) => `<tr><td><span class="muted small">${esc(p.ns)}/</span>${esc(p.name)}</td><td>${statusPill(p.status)}</td>
    <td class="small muted">${esc(p.node)}</td><td>${p.restarts}</td><td class="small muted">${esc(p.age)}</td>
    <td class="admin-only">${p.name.startsWith("control-center") ? "" : `<button class="btn sm danger" onclick="kill('${p.ns}','${p.name}')">Kill</button>`}</td></tr>`).join("");
}
async function renderEvents() {
  const r = await api("/api/events");
  $("events").innerHTML = [
    ...r.activity.map((a) => `<div><span class="t">${hhmmss(a.time)}</span><span class="pill ${a.ok ? "ok" : "bad"}">UI · ${esc(a.user)}</span> ${esc(a.action)}</div>`),
    ...r.events.map((e) => `<div><span class="t">${hhmmss(e.time)}</span><span class="pill ${e.type === "Warning" ? "warn" : ""}">${esc(e.reason)}</span> <b>${esc(e.object)}</b> <span class="muted">${esc(e.message)}</span></div>`),
  ].join("");
}
window.kill = (ns, name) => act(() => post(`/api/pods/${ns}/${name}/kill`), `Pod ${name} deleted. Watch Kubernetes recreate it.`);
window.scale = (ns, name, n) => act(() => post(`/api/scale/${ns}/${name}/${n}`), `${name} scaled to ${n} replica(s)`);

// ------------------------------------------------------------------ devices
async function renderDevices() {
  const r = await api("/api/devices");
  $("devlist").innerHTML = r.devices.map((d) => {
    const last = telem && telem.latest[d.id];
    const cert = d.cert === "valid" ? '<span class="pill ok">valid</span>' : d.cert === "revoked" ? '<span class="pill bad">revoked</span>' : `<span class="pill">${esc(d.cert)}</span>`;
    const pod = d.deployed ? (d.ready ? '<span class="dot ok"></span>running' : '<span class="dot warn"></span>starting') : '<span class="muted">—</span>';
    const btns = d.cert === "valid" ? `<button class="btn sm danger" onclick="revoke('${d.id}')">Revoke</button>`
      : d.deployed ? `<button class="btn sm" onclick="removeDev('${d.id}')">Remove pod</button>` : "";
    return `<tr><td><b>${esc(d.id)}</b></td><td>${cert}</td><td>${pod}</td><td class="small muted">${last ? ago(last.time) : "—"}</td><td class="admin-only">${btns}</td></tr>`;
  }).join("");
}
function showOut(r) { if (r && r.output) { $("devout").hidden = false; $("devout").textContent = r.output; } }
window.enroll = async () => {
  const id = $("newdev").value.trim();
  showOut(await act(() => post(`/api/devices/${encodeURIComponent(id)}`), `Sensor ${id} enrolled and deployed`));
};
window.revoke = async (id) => {
  if (!confirm(`Revoke the certificate of ${id}? The device will be refused at its next connection.`)) return;
  showOut(await act(() => post(`/api/devices/${id}/revoke`), `${id} revoked. Mosquitto is restarting with the new CRL.`));
};
window.removeDev = (id) => act(() => post(`/api/devices/${id}`, "DELETE"), `${id} removed`);

// ------------------------------------------------------------------ security
window.attack = async (kind, btn) => {
  btn.disabled = true; const box = $("r-" + kind); box.className = "result"; box.textContent = "running…";
  try {
    const r = await post(`/api/attack/${kind}`);
    box.className = "result " + (r.verdict === "BLOCKED" ? "ok" : "bad");
    box.innerHTML = `<b>${esc(r.verdict)}</b> · ${esc(hhmmss(r.time))}<br>${esc(r.text)}`;
    setTimeout(renderAlerts, 6000);
  } catch (e) { box.className = "result bad"; box.textContent = e.message; }
  btn.disabled = false;
};
// Collapse consecutive identical alerts (e.g. a revoked device retrying) into one row
function groupAlerts(list) {
  const out = [];
  for (const a of list) {
    const last = out[out.length - 1];
    if (last && last.id === a.id) last.count++; else out.push({ ...a, count: 1 });
  }
  return out;
}
async function renderAlerts() {
  const r = await api("/api/alerts");
  $("k-alerts").textContent = r.available ? r.alerts.length : "n/a";
  if (tab !== "security") return;
  if (!r.available) {
    $("alerts").innerHTML = `<tr><td colspan="5" class="muted">Wazuh not reachable${r.error ? ": " + esc(r.error) : ""}</td></tr>`;
    return;
  }
  if (r.alerts.length === 0) {
    $("alerts").innerHTML = '<tr><td colspan="5" class="muted">No alert in the last 24 h</td></tr>';
    return;
  }
  $("alerts").innerHTML = groupAlerts(r.alerts).map((a) => `<tr><td class="small">${hhmmss(a.time)}</td>
    <td><span class="pill ${a.level >= 10 ? "bad" : a.level >= 6 ? "warn" : ""}">${a.level}</span></td>
    <td class="small muted">${esc(a.id)}</td><td>${esc(a.description)}${a.count > 1 ? ` <span class="pill">×${a.count}</span>` : ""}</td>
    <td class="small muted"><code>${esc(a.log)}</code></td></tr>`).join("");
}

// ------------------------------------------------------------------ data
window.job = (path) => act(() => post(path), "Job created in namespace iot-data");
async function renderJobs() {
  const r = await api("/api/jobs");
  $("jobs").innerHTML = r.jobs.length === 0 ? '<p class="muted">No job yet.</p>' : r.jobs.map((j) =>
    `<div style="margin-bottom:14px"><b>${esc(j.name)}</b> ${statusPill(j.state)}
     <span class="muted small">${hhmmss(j.started)}</span><pre>${esc(j.log || "(waiting for logs)")}</pre></div>`).join("");
}

// ------------------------------------------------------------------ static
async function loadStatic() {
  me = await api("/api/me");
  $("who").textContent = me.name;
  const admin = me.roles.includes("admin");
  $("role").textContent = admin ? "admin" : "viewer"; $("role").classList.toggle("admin", admin);
  document.body.classList.toggle("viewer", !admin);
  $("a-user").textContent = me.name; $("a-roles").textContent = me.roles.join(", ") || "none";
  for (const id of ["grafana-link", "sso-grafana"]) $(id).href = me.grafana;
  $("sso-account").href = me.keycloak;
  const inf = await api("/api/infra");
  $("infra-list").innerHTML = Object.entries(inf).map(([k, v]) => `<dt>${esc(k)}</dt><dd>${esc(v)}</dd>`).join("");
}

// ------------------------------------------------------------------ loop
async function refresh() {
  try {
    [telem, cluster] = await Promise.all([api("/api/telemetry?minutes=10"), api("/api/cluster")]);
    renderOverview(); renderK8s();
    if (tab === "k8s") await renderEvents();
    if (tab === "devices") await renderDevices();
    if (tab === "data") await renderJobs();
  } catch (e) { console.warn(e); }
}
loadStatic().then(() => { refresh(); renderAlerts(); });
setInterval(refresh, 3000);
setInterval(renderAlerts, 15000);
