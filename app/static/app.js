// ipa-source web admin – plain ES module, talks only to /api/v1 (same API a native app can use)
const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
const view = $("#view");
const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const CATEGORIES = ["developer", "entertainment", "games", "lifestyle", "other", "photo-video", "social", "utilities"];

// ------------------------------------------------------------------ api --
async function api(method, path, body, opts = {}) {
  const headers = { "X-Requested-With": "ipa-source" };
  let payload = body;
  if (body !== undefined && !(body instanceof Blob) && !(body instanceof FormData)) {
    headers["Content-Type"] = "application/json";
    payload = JSON.stringify(body);
  }
  const res = await fetch("/api/v1" + path, { method, headers, body: payload, credentials: "same-origin" });
  let data = null;
  try { data = await res.json(); } catch { /* empty */ }
  if (res.status === 401 && !opts.allow401) { renderLogin(); throw new Error("Nicht angemeldet"); }
  if (!res.ok) throw new Error(data?.error?.message || `HTTP ${res.status}`);
  return data;
}

function toast(msg, error = false) {
  const d = document.createElement("div");
  d.textContent = msg; if (error) d.className = "error";
  $("#toast").append(d); setTimeout(() => d.remove(), error ? 6000 : 3000);
}
const guard = (fn) => async (...a) => { try { await fn(...a); } catch (e) { if (e.message !== "Nicht angemeldet") toast(e.message, true); } };
const fmtSize = (n) => n > 1e9 ? (n / 1e9).toFixed(2) + " GB" : n > 1e6 ? (n / 1e6).toFixed(1) + " MB" : Math.max(1, Math.round(n / 1e3)) + " KB";
const fmtDate = (s) => s ? new Date(s).toLocaleString("de-DE", { dateStyle: "medium", timeStyle: "short" }) : "–";
const iconBadge = (a) => ({
  missing: '<span class="badge err">Kein Logo</span>', blank: '<span class="badge err">Leeres Logo</span>',
  custom: '<span class="badge upload">Eigenes Icon</span>', external: '<span class="badge">Externes Icon</span>',
}[a.icon_status] || "");
const originLabel = { release: "Release", artifact: "Artefakt", upload: "Upload", webdav: "WebDAV" };

// "Abbrechen"/"Schließen" must close without form validation (required fields would block it)
$("#modal-body").addEventListener("click", (e) => {
  if (e.target.closest('button[value="cancel"]')) { e.preventDefault(); $("#modal").close(); }
});
// Click on the dark backdrop closes the dialog
$("#modal").addEventListener("click", (e) => { if (e.target === $("#modal")) $("#modal").close(); });

function modal(html, onSubmit) {
  const dlg = $("#modal"), form = $("#modal-body");
  form.innerHTML = html;
  form.querySelectorAll('button[value="cancel"]').forEach((b) => { b.type = "button"; b.formNoValidate = true; });
  form.onsubmit = async (e) => {
    if (e.submitter?.value === "cancel") return;
    e.preventDefault();
    try { if ((await onSubmit?.(new FormData(form), form)) !== false) dlg.close(); }
    catch (err) { toast(err.message, true); }
  };
  dlg.showModal();
  return form;
}

function copyBox(value) {
  return `<div class="copy"><input readonly value="${esc(value)}"><button type="button" class="sm" data-copy="${esc(value)}">Kopieren</button></div>`;
}
document.addEventListener("click", (e) => {
  const v = e.target.closest("[data-copy]")?.dataset.copy;
  if (v) { navigator.clipboard?.writeText(v); toast("Kopiert"); }
});

// --------------------------------------------------------------- router --
const routes = {
  apps: renderApps, app: renderApp, sources: renderSources, github: renderGithubRepos,
  upload: renderUpload, feed: renderFeed, settings: renderSettings, log: renderLog, icon: renderIconDesigner, signing: renderSigning, pairing: renderPairing, appleid: renderAppleId, downloads: renderDownloads,
};
let timer = null;
async function route() {
  clearInterval(timer);
  const [, name = "apps", arg] = location.hash.split("/");
  $$("nav a").forEach((a) => a.classList.toggle("active", a.dataset.nav === (["app", "icon"].includes(name) ? "apps" : name === "github" ? "sources" : name)));
  await guard((routes[name] || renderApps))(arg);
}

async function boot() {
  const info = await (await fetch("/api/v1/info")).json();
  if (info.setup_required) return renderSetup();
  const me = await api("GET", "/me", undefined, { allow401: true }).catch(() => null);
  if (!me) return renderLogin();
  $("#nav").hidden = false;
  pollWorker();
  route();
}
window.addEventListener("hashchange", route);
$("#logout").onclick = guard(async () => { await api("POST", "/auth/logout"); location.hash = ""; location.reload(); });

async function pollWorker() {
  try {
    const s = await api("GET", "/status");
    const w = s.worker;
    $("#worker").textContent = w.running ? `Sync läuft: ${w.running}` : `${s.counts.apps} Apps · ${s.counts.builds} Builds · ${fmtSize(s.counts.bytes)}`;
  } catch { /* ignore */ }
  setTimeout(pollWorker, 5000);
}

// ----------------------------------------------------------------- auth --
function renderSetup() {
  $("#nav").hidden = true;
  view.innerHTML = `<div class="auth panel stack">
    <h1>Einrichtung</h1><p class="muted">Lege den Admin-Benutzer an.</p>
    <form id="f" class="stack">
      <div><label>Benutzername</label><input name="username" value="admin" required autocomplete="username"></div>
      <div><label>Passwort (min. 8 Zeichen)</label><input name="password" type="password" minlength="8" required autocomplete="new-password"></div>
      <button class="primary">Anlegen</button></form></div>`;
  $("#f").onsubmit = guard(async (e) => {
    e.preventDefault();
    await api("POST", "/setup", Object.fromEntries(new FormData(e.target)));
    location.hash = "#/settings"; boot();
  });
}

function renderLogin() {
  $("#nav").hidden = true;
  view.innerHTML = `<div class="auth panel stack">
    <div class="brand"><span class="logo"></span>ipa-source</div>
    <form id="f" class="stack">
      <div><label>Benutzername</label><input name="username" required autocomplete="username" autofocus></div>
      <div><label>Passwort</label><input name="password" type="password" required autocomplete="current-password"></div>
      <button class="primary">Anmelden</button></form></div>`;
  $("#f").onsubmit = guard(async (e) => {
    e.preventDefault();
    await api("POST", "/auth/login", Object.fromEntries(new FormData(e.target)), { allow401: true });
    boot();
  });
}

// ----------------------------------------------------------------- apps --
let appsFilter = "all";
async function renderApps() {
  const { apps: all } = await api("GET", "/apps");
  const tvCount = all.filter((a) => a.platform === "tvos").length;
  const apps = all.filter((a) => appsFilter === "all" || (a.platform || "ios") === appsFilter);
  view.innerHTML = `<div class="head"><div><h1>Apps</h1><div class="muted">${all.length - tvCount} iPhone/iPad${tvCount ? ` · ${tvCount} Apple TV` : ""}</div></div>
    <div class="row"><a class="btn" href="#/upload">IPA hochladen</a><button id="syncall" class="primary">Alle Quellen synchronisieren</button></div></div>
    ${tvCount ? `<div class="row" style="margin-bottom:12px">${[["all", "Alle"], ["ios", "iPhone/iPad"], ["tvos", "Apple TV"]].map(([k, l]) => `<button class="sm ${appsFilter === k ? "primary" : ""}" data-pf="${k}">${l}</button>`).join("")}</div>` : ""}
    ${apps.length ? `<div class="grid">${apps.map((a) => `
      <a class="panel app-card" href="#/app/${a.id}">
        <img class="icon${a.platform === "tvos" ? " tv" : ""}" src="${esc(a.icon || "/default-icon.png")}" alt="">
        <div style="min-width:0">
          <div class="title">${esc(a.name)} ${a.platform === "tvos" ? '<span class="badge">Apple TV</span>' : ""} ${a.visible ? "" : '<span class="badge">versteckt</span>'} ${["missing", "blank"].includes(a.icon_status) ? iconBadge(a) : ""}</div>
          <div class="muted small mono" style="overflow:hidden;text-overflow:ellipsis">${esc(a.bundle_id)}</div>
          <div class="small">${a.latest ? `${esc(a.latest.version)} (${esc(a.latest.build_version)}) <span class="badge ${a.latest.origin}">${originLabel[a.latest.origin]}</span>` : "keine Builds"}
            <span class="muted">· ${a.build_count} Builds</span></div>
        </div></a>`).join("")}</div>`
      : `<div class="panel center muted" style="min-height:200px">Noch keine Apps. Lege eine <a href="#/sources">GitHub-Quelle</a> an oder <a href="#/upload">lade eine IPA hoch</a>.</div>`}`;
  $("#syncall").onclick = guard(async () => { await api("POST", "/sync"); toast("Sync gestartet"); });
  $$("[data-pf]").forEach((b) => (b.onclick = () => { appsFilter = b.dataset.pf; renderApps(); }));
}

async function renderApp(id) {
  const a = await api("GET", `/apps/${id}`);
  view.innerHTML = `
    <div class="head"><div class="row"><img class="icon lg${a.platform === "tvos" ? " tv" : ""}" src="${esc(a.icon || "/default-icon.png")}">
      <div><h1>${esc(a.name)} ${a.platform === "tvos" ? '<span class="badge">Apple TV</span>' : ""}</h1><div class="muted mono small">${esc(a.bundle_id)}</div><div style="margin-top:4px">${iconBadge(a)}</div></div></div>
      <div class="row"><a class="btn ${["missing", "blank"].includes(a.icon_status) ? "primary" : ""}" href="#/icon/${a.id}">Icon gestalten</a>
      <label class="btn">PNG nur für Feed<input type="file" accept="image/png" id="iconfile" hidden></label>
      <button class="danger" id="delapp">App löschen</button></div></div>

    ${a.icon_custom ? `<div class="panel row spread"><div><b>Eigenes Icon</b><div class="muted small">
        ${a.builds.filter((b) => b.icon_injected).length} von ${a.builds.length} Builds enthalten das Icon. Eingebaute Icons ersetzen das Icon der App auf dem Homescreen.</div></div>
      <div class="row"><label class="check"><input type="checkbox" id="autoinj" ${a.auto_inject ? "checked" : ""}> Neue Builds automatisch</label>
        <button id="injall" class="primary sm">In alle Builds einbauen</button><button id="rmicon" class="sm danger">Entfernen</button></div></div>` : ""}

    <div class="panel"><h2>Builds</h2>
      <table><thead><tr><th>Version</th><th>Herkunft</th><th>Datum</th><th>Größe</th><th>Icon</th><th>Im Feed</th><th>Fixiert</th><th></th></tr></thead><tbody>
      ${a.builds.map((b) => `<tr data-id="${b.id}">
        <td><b>${esc(b.version)}</b> <span class="muted">(${esc(b.build_version)})</span>${b.min_os ? `<div class="muted small">ab ${a.platform === "tvos" ? "tvOS" : "iOS"} ${esc(b.min_os)}</div>` : ""}</td>
        <td><span class="badge ${b.origin}">${originLabel[b.origin]}</span><div class="muted small">${esc(b.repo || "")} ${b.origin === "release" ? esc(b.origin_ref) : ""}</div></td>
        <td class="small">${fmtDate(b.date)}</td><td class="small">${fmtSize(b.size)}</td>
        <td class="small">${b.icon_state ? `<span class="badge ${b.icon_state.startsWith("Fehler") ? "err" : ""}" title="${esc(b.icon_state)}">${esc(b.icon_state.slice(0, 20))}</span>` : b.icon_injected ? '<span class="badge release">eingebaut</span>' : '<span class="muted">–</span>'}</td>
        <td><input type="checkbox" data-f="visible" ${b.visible ? "checked" : ""}></td>
        <td><input type="checkbox" data-f="pinned" ${b.pinned ? "checked" : ""} title="Wird von der Aufbewahrung nicht gelöscht"></td>
        <td class="row" style="justify-content:flex-end">${a.platform === "tvos" ? '<button class="sm primary" data-atv>Auf Apple TV</button>' : '<button class="sm primary" data-sign>Installieren</button><button class="sm" data-apple title="Mit kostenloser Apple-ID signieren und per WLAN installieren">Apple-ID</button>'}<a class="btn sm" href="${esc(b.download_url)}">Laden</a>
          <button class="sm" data-notes>Notizen</button><button class="sm danger" data-del>Löschen</button></td></tr>`).join("")}
      </tbody></table></div>

    <form class="panel" id="meta"><h2>Store-Angaben</h2><div class="form">
      <div><label>Name</label><input name="name" value="${esc(a.name)}"></div>
      <div><label>Untertitel</label><input name="subtitle" value="${esc(a.subtitle)}"></div>
      <div><label>Entwickler</label><input name="developer" value="${esc(a.developer)}" placeholder="Standard aus Einstellungen"></div>
      <div><label>Kategorie</label><select name="category">${CATEGORIES.map((c) => `<option ${c === a.category ? "selected" : ""}>${c}</option>`).join("")}</select></div>
      <div><label>Farbe</label><input name="tint" value="${esc(a.tint)}" placeholder="#5C7AEA"></div>
      <div><label>Externe Icon-URL (optional)</label><input name="icon_url" value="${esc(a.icon_url)}"></div>
      <div class="full"><label>Beschreibung</label><textarea name="description">${esc(a.description)}</textarea></div>
      <div class="full"><label>Screenshot-URLs (eine pro Zeile)</label><textarea name="screenshots">${esc(a.screenshots.map((s) => (typeof s === "string" ? s : s.imageURL)).join("\n"))}</textarea></div>
      <div><label>Zusätzliche Entitlements (eine pro Zeile)</label><textarea name="entitlements" class="mono">${esc(a.entitlements.join("\n"))}</textarea></div>
      <div><label>Zusätzliche Privacy-Texte (JSON)</label><textarea name="privacy" class="mono">${esc(JSON.stringify(a.privacy, null, 1))}</textarea></div>
      <label class="check full"><input type="checkbox" name="visible" ${a.visible ? "checked" : ""}> Im Feed anzeigen</label>
      <div class="full"><button class="primary">Speichern</button></div></div></form>`;

  $("#meta").onsubmit = guard(async (e) => {
    e.preventDefault();
    const f = new FormData(e.target);
    let privacy = {};
    try { privacy = JSON.parse(f.get("privacy") || "{}"); } catch { throw new Error("Privacy ist kein gültiges JSON"); }
    await api("PATCH", `/apps/${id}`, {
      name: f.get("name"), subtitle: f.get("subtitle"), developer: f.get("developer"), category: f.get("category"),
      tint: f.get("tint"), icon_url: f.get("icon_url"), description: f.get("description"), visible: f.get("visible") === "on",
      screenshots: f.get("screenshots").split("\n").map((s) => s.trim()).filter(Boolean),
      entitlements: f.get("entitlements").split("\n").map((s) => s.trim()).filter(Boolean), privacy,
    });
    toast("Gespeichert"); renderApp(id);
  });
  $("#autoinj")?.addEventListener("change", guard(async (e) => { await api("PATCH", `/apps/${id}`, { auto_inject: e.target.checked }); toast("Gespeichert"); }));
  $("#injall")?.addEventListener("click", guard(async () => { await api("POST", `/apps/${id}/inject-icon`, {}); toast("Icon wird eingebaut"); renderApp(id); }));
  $("#rmicon")?.addEventListener("click", guard(async () => {
    if (!confirm("Eigenes Icon entfernen? Bereits eingebaute Icons bleiben in den Builds.")) return;
    await api("DELETE", `/apps/${id}/custom-icon`); renderApp(id);
  }));
  if (a.builds.some((b) => ["wartet", "läuft"].includes(b.icon_state))) {
    clearInterval(timer);
    timer = setInterval(() => { if (location.hash === `#/app/${id}`) renderApp(id); else clearInterval(timer); }, 2500);
  }
  $("#iconfile").onchange = guard(async (e) => {
    await api("PUT", `/apps/${id}/icon`, e.target.files[0]); toast("Icon gespeichert"); renderApp(id);
  });
  $("#delapp").onclick = guard(async () => {
    if (!confirm(`„${a.name}“ mit allen Builds löschen?`)) return;
    await api("DELETE", `/apps/${id}`); location.hash = "#/apps";
  });
  $$("tr[data-id]").forEach((tr) => {
    const bid = tr.dataset.id, b = a.builds.find((x) => String(x.id) === bid);
    $$("input[data-f]", tr).forEach((cb) => cb.onchange = guard(async () => { await api("PATCH", `/builds/${bid}`, { [cb.dataset.f]: cb.checked }); toast("Gespeichert"); }));
    $("[data-del]", tr).onclick = guard(async () => { if (!confirm("Build löschen?")) return; await api("DELETE", `/builds/${bid}`); renderApp(id); });
    $("[data-sign]", tr)?.addEventListener("click", () => signFlow(b, a));
    $("[data-apple]", tr)?.addEventListener("click", guard(() => appleBuildDialog(b, a)));
    $("[data-atv]", tr)?.addEventListener("click", guard(() => appleTvDialog(b, a)));
    $("[data-notes]", tr).onclick = () => modal(`<h2>Release-Notizen</h2><textarea name="notes" style="min-height:180px">${esc(b.notes)}</textarea>
      <div class="row" style="margin-top:12px"><button class="primary">Speichern</button><button value="cancel">Abbrechen</button></div>`,
      async (f) => { await api("PATCH", `/builds/${bid}`, { notes: f.get("notes") }); renderApp(id); });
  });
}

// -------------------------------------------------------------- sources --
function sourceForm(s = {}) {
  const v = (k, d) => esc(s[k] ?? d);
  const c = (k, d) => (s[k] ?? d) ? "checked" : "";
  const kind = s.kind || "github";
  return `<h2>${s.id ? "Quelle bearbeiten" : "Quelle hinzufügen"}</h2><div class="form">
    ${s.id ? `<div class="full"><label>${esc(s.provider || "GitHub")}</label><input value="${esc(s.web_url || s.repo)}" readonly></div>`
      : `<div><label>Anbieter</label><select name="kind" data-kind><option value="github" ${kind === "github" ? "selected" : ""}>GitHub</option><option value="gitea" ${kind === "gitea" ? "selected" : ""}>Gitea / Forgejo / Codeberg</option></select></div>
    <div data-gitea ${kind === "gitea" ? "" : "hidden"}><label>Server</label><input name="host" value="${v("host", "https://codeberg.org")}"></div>
    <div class="full"><label>Repository – owner/name oder einfach die URL einfügen</label><input name="repo" value="${v("repo", "")}" required placeholder="z. B. claration/Feather oder https://codeberg.org/owner/app"></div>`}
    <div class="full"><label>Anzeigename (optional)</label><input name="label" value="${v("label", "")}"></div>
    <label class="check"><input type="checkbox" name="use_releases" ${c("use_releases", true)}> Releases</label>
    <label class="check" data-gh ${kind === "gitea" ? "hidden" : ""}><input type="checkbox" name="use_artifacts" ${c("use_artifacts", false)}> Actions-Artefakte</label>
    <label class="check"><input type="checkbox" name="include_prereleases" ${c("include_prereleases", false)}> Pre-Releases</label>
    <label class="check"><input type="checkbox" name="enabled" ${c("enabled", true)}> Aktiv</label>
    <div><label>Dateimuster (Release / im Artefakt)</label><input name="asset_pattern" value="${v("asset_pattern", "*.ipa")}"></div>
    <div data-gh ${kind === "gitea" ? "hidden" : ""}><label>Artefakt-Name (Glob)</label><input name="artifact_name" value="${v("artifact_name", "*")}"></div>
    <div data-gh ${kind === "gitea" ? "hidden" : ""}><label>Nur Branch (leer = alle)</label><input name="artifact_branch" value="${v("artifact_branch", "")}"></div>
    <div><label>Releases behalten</label><input name="keep_releases" type="number" min="0" value="${v("keep_releases", s.id ? 5 : 3)}"></div>
    <div data-gh ${kind === "gitea" ? "hidden" : ""}><label>Artefakte behalten</label><input name="keep_artifacts" type="number" min="0" value="${v("keep_artifacts", 3)}"></div>
    <div class="full" data-gitea ${kind === "gitea" ? "" : "hidden"}><label>Zugangstoken (nur für private Repos)</label><input name="token" type="password" placeholder="${s.has_token ? "gespeichert – leer lassen zum Behalten" : "optional"}" autocomplete="off"></div>
  </div><div class="row" style="margin-top:16px"><button class="primary">Speichern</button><button value="cancel">Abbrechen</button></div>`;
}
function bindSourceForm(form) {
  const sel = form.querySelector("[data-kind]");
  const repo = form.querySelector("[name=repo]");
  const sync = () => {
    const g = sel.value === "gitea";
    form.querySelectorAll("[data-gitea]").forEach((e) => (e.hidden = !g));
    form.querySelectorAll("[data-gh]").forEach((e) => (e.hidden = g));
  };
  if (sel) {
    sel.onchange = sync;
    repo.addEventListener("input", () => {   // pasted URL decides the provider
      const m = repo.value.trim().match(/^(https?:\/\/)?([^/\s]+)\/[^/\s]+\/[^/\s]+/);
      if (!m || !m[2].includes(".")) return;
      const gh = /^(www\.)?github\.com$/i.test(m[2]);
      sel.value = gh ? "github" : "gitea";
      if (!gh) form.querySelector("[name=host]").value = (m[1] || "https://") + m[2];
      sync();
    });
  }
  return form;
}
const sourcePayload = (f) => ({
  ...(f.get("repo") !== null ? { repo: f.get("repo"), kind: f.get("kind"), host: f.get("host") } : {}),
  ...(f.get("token") ? { token: f.get("token") } : {}),
  label: f.get("label") || "",
  use_releases: f.get("use_releases") === "on", use_artifacts: f.get("use_artifacts") === "on",
  include_prereleases: f.get("include_prereleases") === "on", enabled: f.get("enabled") === "on",
  asset_pattern: f.get("asset_pattern"), artifact_name: f.get("artifact_name"), artifact_branch: f.get("artifact_branch"),
  keep_releases: +f.get("keep_releases"), keep_artifacts: +f.get("keep_artifacts"),
});

async function renderSources() {
  const [{ sources }, gh] = await Promise.all([api("GET", "/sources"), api("GET", "/github")]);
  view.innerHTML = `<div class="head"><div><h1>Quellen</h1>
      <div class="muted">${gh.connected ? `Verbunden als <b>${esc(gh.user || "?")}</b>` : `Nicht mit GitHub verbunden – <a href="#/settings">verbinden</a>`}</div></div>
    <div class="row"><a class="btn" href="#/github">Aus meinen GitHub-Repos wählen</a><button class="primary" id="add">Quelle hinzufügen</button></div></div>
    <div class="muted small" style="margin:-10px 0 16px">Auch fremde öffentliche Repos auf GitHub, Codeberg, Gitea oder Forgejo – neue Releases werden automatisch geladen. Ohne GitHub-Token erlaubt GitHub nur 60 Abfragen pro Stunde.</div>
    <div class="panel">${sources.length ? `<table><thead><tr><th>Repository</th><th>Holt</th><th>Builds</th><th>Letzter Sync</th><th></th></tr></thead><tbody>
      ${sources.map((s) => `<tr data-id="${s.id}">
        <td><a href="${esc(s.web_url)}" target="_blank" rel="noopener"><b>${esc(s.label || s.repo)}</b></a> <span class="badge">${esc(s.provider)}</span> ${s.enabled ? "" : '<span class="badge">inaktiv</span>'}${s.syncing ? ' <span class="badge">läuft …</span>' : ""}${s.label ? `<div class="muted small">${esc(s.repo)}</div>` : ""}${s.kind === "gitea" && !s.host.includes("codeberg.org") ? `<div class="muted small">${esc(s.host)}</div>` : ""}</td>
        <td class="small">${[s.use_releases && "Releases", s.use_artifacts && `Artefakte${s.artifact_branch ? ` (${esc(s.artifact_branch)})` : ""}`].filter(Boolean).join(", ")}</td>
        <td>${s.build_count}</td>
        <td class="small">${fmtDate(s.last_sync_at)}<div class="muted">${esc(s.last_status)}</div>${s.last_error ? `<div class="badge err" title="${esc(s.last_error)}">Fehler</div>` : ""}</td>
        <td class="row" style="justify-content:flex-end"><button class="sm" data-sync>Sync</button><button class="sm" data-edit>Bearbeiten</button><button class="sm danger" data-del>Entfernen</button></td></tr>`).join("")}
      </tbody></table>` : `<div class="muted">Noch keine Quellen.</div>`}</div>`;
  $("#add").onclick = () => bindSourceForm(modal(sourceForm(), async (f) => { await api("POST", "/sources", sourcePayload(f)); toast("Quelle angelegt, Sync läuft"); renderSources(); }));
  $$("tr[data-id]").forEach((tr) => {
    const s = sources.find((x) => String(x.id) === tr.dataset.id);
    $("[data-sync]", tr).onclick = guard(async () => { await api("POST", `/sources/${s.id}/sync`); toast("Sync gestartet"); setTimeout(renderSources, 1500); });
    $("[data-edit]", tr).onclick = () => modal(sourceForm(s), async (f) => { await api("PATCH", `/sources/${s.id}`, sourcePayload(f)); renderSources(); });
    $("[data-del]", tr).onclick = () => modal(`<h2>${esc(s.repo)} entfernen?</h2>
      <label class="check"><input type="checkbox" name="builds"> Auch die ${s.build_count} geladenen Builds löschen</label>
      <div class="row" style="margin-top:16px"><button class="primary">Entfernen</button><button value="cancel">Abbrechen</button></div>`,
      async (f) => { await api("DELETE", `/sources/${s.id}?delete_builds=${f.get("builds") === "on" ? 1 : 0}`); renderSources(); });
  });
  if (sources.some((s) => s.syncing)) timer = setInterval(() => location.hash.startsWith("#/sources") && renderSources(), 4000);
}

async function renderGithubRepos() {
  view.innerHTML = `<div class="head"><div><h1>Meine GitHub-Repos</h1><div class="muted">Repos scannen und als Quelle übernehmen</div></div>
    <div class="row"><input id="filter" placeholder="Filtern …" style="width:200px"><button id="scanall">Alle sichtbaren scannen</button></div></div>
    <div class="panel" id="list"><div class="muted">Lade Repos …</div></div>`;
  const { repos } = await api("GET", "/github/repos");
  const scans = {};
  const draw = () => {
    const q = $("#filter").value.toLowerCase();
    const shown = repos.filter((r) => !r.archived && r.full_name.toLowerCase().includes(q));
    $("#list").innerHTML = `<table><thead><tr><th>Repository</th><th>Fund</th><th></th></tr></thead><tbody>${shown.map((r) => {
      const s = scans[r.full_name];
      const found = !s ? '<span class="muted small">nicht gescannt</span>' : s === "…" ? '<span class="muted small">scanne …</span>'
        : s.error && !s.suggested ? `<span class="badge err" title="${esc(s.error)}">Fehler</span>`
        : `${s.releases_with_ipa ? `<span class="badge release">${s.releases_with_ipa} Releases mit IPA</span> ` : ""}${s.artifact_names.map((a) => `<span class="badge artifact">${esc(a.name)} ×${a.count}</span>`).join(" ")}${!s.suggested ? '<span class="muted small">keine IPAs gefunden</span>' : ""}`;
      return `<tr data-repo="${esc(r.full_name)}"><td><b>${esc(r.full_name)}</b> ${r.private ? '<span class="badge">privat</span>' : ""}<div class="muted small">${esc(r.description)}</div></td>
        <td>${found}</td><td class="row" style="justify-content:flex-end">${r.source_id ? '<span class="badge release">Quelle</span>'
          : `<button class="sm" data-scan>Scannen</button><button class="sm ${s?.suggested ? "primary" : ""}" data-add>Hinzufügen</button>`}</td></tr>`;
    }).join("")}</tbody></table>`;
    $$("tr[data-repo]").forEach((tr) => {
      const name = tr.dataset.repo;
      $("[data-scan]", tr)?.addEventListener("click", () => scan(name));
      $("[data-add]", tr)?.addEventListener("click", () => {
        const s = scans[name] && scans[name] !== "…" ? scans[name] : null;
        const art = s?.artifact_names?.find((a) => a.ipa_like ?? /ipa|ios/i.test(a.name));
        modal(sourceForm({ repo: name, use_releases: !s || s.releases_with_ipa > 0, use_artifacts: !!art, artifact_name: art ? (art.pattern || art.name) : "*" }),
          async (f) => { await api("POST", "/sources", sourcePayload(f)); toast("Quelle angelegt, Sync läuft"); repos.find((r) => r.full_name === name).source_id = 1; draw(); });
      });
    });
  };
  const scan = async (name) => {
    scans[name] = "…"; draw();
    const [o, r] = name.split("/");
    try { scans[name] = await api("GET", `/github/repos/${o}/${r}/scan`); } catch (e) { scans[name] = { error: e.message, artifact_names: [] }; }
    draw();
  };
  $("#filter").oninput = draw;
  $("#scanall").onclick = async () => {
    const q = $("#filter").value.toLowerCase();
    const todo = repos.filter((r) => !r.archived && !r.source_id && r.full_name.toLowerCase().includes(q) && !scans[r.full_name]).map((r) => r.full_name);
    const workers = Array.from({ length: 4 }, async () => { while (todo.length) await scan(todo.shift()); });
    await Promise.all(workers);
  };
  draw();
}

// ------------------------------------------------- signing & installing --
const isIOS = /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
const typeLabel = { development: "Development", adhoc: "Ad Hoc", enterprise: "Enterprise", appstore: "App Store", distribution: "Distribution" };

// Options as delivered by /sign-options: checkboxes, selects and texts, grouped
function signOptionFields(so, values, perApp) {
  const groups = {};
  so.options.filter((o) => perApp || !o.per_app).forEach((o) => (groups[o.group] ||= []).push(o));
  const field = (o) => {
    const v = values[o.key];
    if (o.kind === "bool") return `<label class="check" style="margin-top:8px"><input type="checkbox" data-opt="${o.key}" ${v ? "checked" : ""}> ${esc(o.label)}</label>
      ${o.description ? `<div class="muted small" style="margin-left:26px">${esc(o.description)}</div>` : ""}`;
    if (o.kind === "choice") return `<div style="margin-top:8px"><label>${esc(o.label)}</label><select data-opt="${o.key}"><option value="">Unverändert</option>${
      o.choices.map((c) => `<option value="${esc(c.value)}" ${v === c.value ? "selected" : ""}>${esc(c.label)}</option>`).join("")}</select></div>`;
    return `<div style="margin-top:8px"><label>${esc(o.label)}</label><input data-opt="${o.key}" value="${esc(v || "")}" placeholder="${esc(o.description)}" autocomplete="off"></div>`;
  };
  const lib = !perApp ? "" : (so.tweaks.length ? so.tweaks.map((t) => `<label class="check" style="margin-top:8px">
      <input type="checkbox" data-tweak="${t.id}" ${(values.tweaks || []).includes(t.id) ? "checked" : ""}> ${esc(t.name)} <span class="muted small">${esc(t.filename)}</span></label>`).join("")
    : '<div class="muted small">Eigene .dylib- und .deb-Dateien lädst du unter „Signieren“ hoch.</div>');
  return Object.entries(groups).map(([g, os]) => `<div style="margin-top:14px"><b class="small">${esc(g)}</b>${g === "Tweaks" ? lib : ""}${os.map(field).join("")}</div>`).join("");
}

function readSignOptions(root) {
  const out = {};
  root.querySelectorAll("[data-opt]").forEach((el) => {
    const v = el.type === "checkbox" ? el.checked : el.value.trim();
    if (v) out[el.dataset.opt] = v;
  });
  const t = [...root.querySelectorAll("[data-tweak]:checked")].map((el) => +el.dataset.tweak);
  if (t.length) out.tweaks = t;
  return out;
}

async function tweakPanel(el) {
  const so = await api("GET", "/sign-options");
  el.innerHTML = `<div class="row spread"><h2>Tweaks und Standard-Optionen</h2><button class="sm" id="addtweak">.dylib / .deb hochladen</button></div>
    ${so.tweaks.map((t) => `<div class="row spread" style="margin-top:8px"><div><b>${esc(t.name)}</b> <span class="muted small">${esc(t.filename)} · ${fmtSize(t.size)}</span></div>
      <button class="sm danger" data-del="${t.id}">Löschen</button></div>`).join("") || '<p class="muted small">Noch keine Tweaks. Hochgeladene Tweaks wählst du beim Signieren pro App aus.</p>'}
    <details style="margin-top:12px"><summary>Standard-Optionen für alle Apps</summary><p class="muted small">Gelten, solange du für eine App nichts anderes wählst.</p>
      ${signOptionFields(so, so.defaults, false)}<button class="primary sm" id="savedef" style="margin-top:14px">Speichern</button></details>`;
  $("#addtweak", el).onclick = () => {
    const i = Object.assign(document.createElement("input"), { type: "file", accept: ".dylib,.deb" });
    i.onchange = guard(async () => {
      const f = i.files[0];
      const r = await fetch(`/api/v1/tweaks?filename=${encodeURIComponent(f.name)}`, { method: "PUT", body: f, headers: { "Content-Type": "application/octet-stream", "X-Requested-With": "ipa-source" } });
      if (!r.ok) throw new Error((await r.json().catch(() => ({}))).error?.message || `HTTP ${r.status}`);
      toast("Tweak gespeichert"); tweakPanel(el);
    });
    i.click();
  };
  el.querySelectorAll("[data-del]").forEach((b) => b.onclick = guard(async () => {
    if (!confirm("Tweak löschen?")) return;
    await api("DELETE", `/tweaks/${b.dataset.del}`); tweakPanel(el);
  }));
  $("#savedef", el).onclick = guard(async () => { await api("PUT", "/sign-options", { defaults: readSignOptions(el) }); toast("Gespeichert"); });
}

async function signFlow(build, app) {
  const { certs: list, capabilities: caps } = await api("GET", "/certs");
  if (!caps.zsign) return toast("zsign ist auf dem Server nicht installiert – siehe README", true);
  if (!list.length) {
    if (confirm("Noch kein Signier-Zertifikat hinterlegt. Jetzt hinzufügen?")) location.hash = "#/signing";
    return;
  }
  const so = await api("GET", "/sign-options");
  const form = modal(`<h2>${esc(app.name)} ${esc(build.version)} (${esc(build.build_version)})</h2>
    <p class="muted small">Der Server signiert die IPA mit deinem Zertifikat. Danach installierst du sie direkt per Link auf dem iPhone oder per USB-Kabel am Server.</p>
    ${list.length > 1 ? `<div><label>Zertifikat</label><select name="cert">${list.map((c) => `<option value="${c.id}" ${c.is_default ? "selected" : ""}>${esc(c.name)} – ${typeLabel[c.profile_type] || c.profile_type}${c.expired ? " (abgelaufen)" : ""}</option>`).join("")}</select></div>` : `<div class="muted small">Zertifikat: <b>${esc(list[0].name)}</b></div>`}
    <details style="margin-top:12px" ${Object.keys(app.sign_options || {}).length ? "open" : ""}><summary>Optionen und Tweaks</summary>
      ${so.available ? signOptionFields(so, app.sign_options || {}, true) : '<div class="muted small">ipas-tweak fehlt in diesem Image.</div>'}</details>
    <details style="margin-top:10px"><summary class="small">Erweitert</summary>
      <div style="margin-top:8px"><label>Bundle-ID (leer = unverändert ${esc(app.bundle_id)})</label>
      <input name="bundle_id" placeholder="z. B. ${esc(app.bundle_id)}.zweit" autocomplete="off" autocapitalize="off">
      <div class="muted small">Eine andere Bundle-ID installiert die App zusätzlich statt sie zu ersetzen.</div></div></details>
    <div id="signstate" class="stack" style="margin-top:14px"></div>
    <div class="row" style="margin-top:16px"><button class="primary" id="dosign">Signieren</button><button value="cancel">Schließen</button></div>`);
  const stateEl = $("#signstate", form);
  const poll = async (sid) => {
    for (;;) {
      const s = await api("GET", `/signed/${sid}`);
      if (s.status === "fertig") { stateEl.innerHTML = await signedActions(s); bindSignedActions(stateEl, s); $("#dosign", form).hidden = true; return; }
      if (s.status === "fehler") {
        const d = await api("GET", `/signed/${sid}?log=1`);
        stateEl.innerHTML = `<div><span class="badge err">Fehler</span> ${esc(s.error)}</div>
          <details><summary class="small">Log anzeigen</summary><pre class="mono small" style="max-height:40vh;overflow:auto;white-space:pre-wrap">${esc(d.log || "(leer)")}</pre></details>`;
        $("#dosign", form).disabled = false; return;
      }
      stateEl.innerHTML = `<div class="muted">${s.status === "wartet" ? "wartet …" : "wird signiert … (große Apps brauchen etwa 1 Minute pro 10 GB)"}</div><progress></progress>`;
      if (!$("#modal").open) return;
      await sleep(1500);
    }
  };
  $("#dosign", form).onclick = guard(async (e) => {
    e.preventDefault();
    $("#dosign", form).disabled = true;
    const cert = form.querySelector("[name=cert]")?.value;
    const bid = form.querySelector("[name=bundle_id]")?.value.trim();
    const options = so.available ? readSignOptions(form) : {};
    const s = await api("POST", `/builds/${build.id}/sign`, { ...(cert ? { cert_id: +cert } : {}), ...(bid ? { bundle_id: bid } : {}), options });
    app.sign_options = options;
    poll(s.id);
  });
}

async function signedActions(s) {
  let devs = { devices: [] };
  try { devs = await api("GET", "/devices"); } catch { /* */ }
  const usable = devs.devices.filter((d) => d.paired);
  return `<div><span class="badge release">signiert</span>${(s.options || {}).filepicker ? ' <span class="badge upload">File Picker Fix</span>' : ""} <span class="muted small">${fmtSize(s.size)} · ${esc(s.cert_name)}${s.outdated ? ' · <b>veraltet</b> (Build wurde geändert)' : ""}</span></div>
    ${s.ota_ready ? (isIOS
      ? `<a class="btn primary" href="${esc(s.itms_url)}" style="justify-content:center">Auf diesem Gerät installieren</a>`
      : `<div><label>Installationslink fürs iPhone (in Safari öffnen)</label>${copyBox(s.install_page)}</div>`)
      : '<div class="small"><span class="badge err">kein HTTPS</span> Für die Installation per Link braucht der Server eine https://-Adresse (BASE_URL).</div>'}
    ${usable.length ? `<div class="row"><select data-udid style="flex:1">${usable.map((d) => `<option value="${esc(d.udid)}">${esc(d.name || d.udid)} (iOS ${esc(d.ios)})</option>`).join("")}</select><button class="sm" data-usb>Per USB installieren</button></div><div data-usbstate></div>` : ""}
    <div class="row"><a class="btn sm" href="${esc(s.download_url)}">Signierte IPA laden</a></div>`;
}

function bindSignedActions(el, s) {
  const btn = $("[data-usb]", el);
  if (!btn) return;
  btn.onclick = guard(async (e) => {
    e.preventDefault();
    btn.disabled = true;
    const st = $("[data-usbstate]", el);
    let j = await api("POST", `/signed/${s.id}/install-usb`, { udid: $("[data-udid]", el).value });
    while (j.status === "läuft") {
      st.innerHTML = `<progress max="100" value="${j.progress || 0}"></progress><div class="small muted">${esc(j.message)}</div>`;
      await sleep(1500);
      j = await api("GET", `/jobs/${j.id}`);
    }
    st.innerHTML = j.status === "fertig" ? '<div>✓ Installiert</div>'
      : `<div><span class="badge err">Fehler</span> ${esc(j.message)}</div>
         <details><summary class="small">Log anzeigen</summary><pre class="mono small" style="max-height:40vh;overflow:auto;white-space:pre-wrap">${esc(j.log || "(leer)")}</pre></details>`;
    btn.disabled = false;
  });
}

// Device list loads after the page so a slow/hung usbmuxd never blocks rendering.
async function fetchDevices(refresh) {
  try { return await api("GET", "/devices" + (refresh ? "?refresh=1" : "")); }
  catch (e) { return { available: true, devices: [], usbmuxd_error: e.message }; }
}

function usbmuxdHint(devs) {
  if (devs.usbmuxd_error) return `<div class="small"><span class="badge err">usbmuxd</span> ${esc(devs.usbmuxd_error)}</div>`;
  return "";
}

async function loadSigningDevices(refresh) {
  const box = $("#devlist");
  if (!box) return;
  if (refresh) box.innerHTML = '<div class="muted small">Suche Geräte …</div>';
  const devs = await fetchDevices(refresh);
  if (!$("#devlist")) return;
  box.innerHTML = devs.usbmuxd_error ? usbmuxdHint(devs)
    : !devs.available ? '<div class="muted small">libimobiledevice ist nicht verfügbar. Für USB-Installation das iPhone an den Docker-Host anschließen und den usbmuxd-Socket in den Container einbinden (siehe README).</div>'
    : devs.devices.length ? `<table><tbody>${devs.devices.map((d) => `<tr data-udid="${esc(d.udid)}"><td><b>${esc(d.name || "Unbekanntes Gerät")}</b><div class="muted small mono">${esc(d.udid)}</div>${d.error ? `<div class="small muted">${esc(d.error)}</div>` : ""}</td>
        <td class="small">${d.ios ? "iOS " + esc(d.ios) : ""} ${esc(d.model)}</td><td><span class="badge">${d.connection === "usb" ? "USB" : "WLAN"}</span></td>
        <td style="text-align:right">${d.paired ? '<span class="badge release">gekoppelt</span>' : '<button class="sm primary" data-pair>Koppeln</button>'}</td></tr>`).join("")}</tbody></table>`
    : `<div class="muted small">Kein iPhone gefunden. Per USB anschließen und entsperren.${devs.usbmuxd ? (devs.usbmuxd_remote ? ` (verbunden mit ${esc(devs.usbmuxd_remote)})` : "") : " (usbmuxd nicht eingebunden – Socket mounten oder USBMUXD_SOCKET_ADDRESS setzen)"}</div>`;
  $$("tr[data-udid]", box).forEach((tr) => {
    $("[data-pair]", tr)?.addEventListener("click", guard(async () => {
      toast("Bitte auf dem iPhone „Vertrauen“ antippen …");
      const r = await fetch(`/api/v1/devices/${encodeURIComponent(tr.dataset.udid)}/pair`, { method: "POST", headers: { "X-Requested-With": "ipa-source" } });
      const d = await r.json(); toast(d.message || d?.error?.message, !d.ok); loadSigningDevices(true);
    }));
  });
}

async function renderSigning() {
  const [{ certs: list, capabilities: caps }, { signed }] = await Promise.all([api("GET", "/certs"), api("GET", "/signed")]);
  const now = new Date().toISOString();
  view.innerHTML = `<div class="head"><div><h1>Signieren &amp; Installieren</h1>
      <div class="muted">Der Server signiert IPAs selbst (zsign) und installiert sie per Link oder USB – ohne Signier-App auf dem iPhone.</div></div></div>
    ${!caps.zsign ? '<div class="panel"><span class="badge err">zsign fehlt</span> Das Docker-Image ab Version 0.4 enthält zsign. Bitte Image aktualisieren.</div>' : ""}

    <div class="panel"><div class="row spread"><h2>Zertifikate</h2><button class="primary sm" id="addcert">Zertifikat hinzufügen</button></div>
      ${list.length ? `<table><thead><tr><th>Name</th><th>Typ</th><th>Gültig bis</th><th>Geräte</th><th></th></tr></thead><tbody>${list.map((c) => `<tr data-id="${c.id}">
        <td><b>${esc(c.name)}</b> ${c.is_default ? '<span class="badge release">Standard</span>' : ""}<div class="muted small">${esc(c.cert_cn)}<br>Team ${esc(c.team_name || c.team_id)} · App-ID <span class="mono">${esc(c.app_id)}</span></div></td>
        <td class="small">${typeLabel[c.profile_type] || esc(c.profile_type)}<div>${(c.platforms || ["ios"]).map((x) => `<span class="badge">${x === "tvos" ? "tvOS" : "iOS"}</span>`).join(" ")}</div></td>
        <td class="small">Zert.: ${fmtDate(c.cert_expires)}<br>Profil: ${fmtDate(c.profile_expires)} ${c.expired ? '<span class="badge err">abgelaufen</span>' : ""}</td>
        <td class="small">${c.profile_type === "enterprise" ? "alle" : c.devices.length}</td>
        <td class="row" style="justify-content:flex-end">${c.wildcard ? "" : `<label class="check small" title="Nur nötig, wenn Apps mit Original-Bundle-ID nicht installieren. Dann ersetzen sich alle Apps dieses Profils gegenseitig."><input type="checkbox" data-adapt ${c.adapt_bundle_id ? "checked" : ""}> Bundle-ID an Profil anpassen</label>`}
          ${c.is_default ? "" : '<button class="sm" data-def>Als Standard</button>'}<button class="sm danger" data-del>Löschen</button></td></tr>`).join("")}</tbody></table>`
        : '<div class="muted">Noch kein Zertifikat. Du brauchst die .p12-Datei, ihr Passwort und das passende Provisioning-Profil (.mobileprovision).</div>'}
      <div class="muted small" style="margin-top:10px">Das Passwort wird verschlüsselt gespeichert; die Dateien liegen nur auf deinem Server (<code>/data/certs</code>).</div></div>

    <div class="panel" id="tweakpanel"></div>

    <div class="panel"><div class="row spread"><h2>Geräte per USB</h2><button class="sm" id="refreshdev">Aktualisieren</button></div>
      <div id="devlist"><div class="muted small">Suche Geräte …</div></div></div>

    <div class="panel"><h2>Signierte IPAs</h2>
      ${signed.length ? `<table><thead><tr><th>App</th><th>Zertifikat</th><th>Status</th><th></th></tr></thead><tbody>${signed.map((x) => `<tr data-sid="${x.id}">
        <td><a href="#/app/${x.app_id}"><b>${esc(x.app_name)}</b></a> ${esc(x.version)} (${esc(x.build_version)})<div class="muted small mono">${esc(x.bundle_id)}${(x.options || {}).filepicker ? ' <span class="badge upload">File Picker Fix</span>' : ""}</div><div class="muted small">${fmtDate(x.finished_at || x.created_at)}${x.size ? " · " + fmtSize(x.size) : ""}</div></td>
        <td class="small">${esc(x.cert_name)}</td>
        <td>${x.status === "fertig" ? `<span class="badge release">bereit</span>${x.outdated ? ' <span class="badge">veraltet</span>' : ""}` : x.status === "fehler" ? `<span class="badge err" title="${esc(x.error)}">Fehler</span>` : `<span class="badge">${esc(x.status)}</span>`}</td>
        <td class="row" style="justify-content:flex-end">${x.status === "fertig" ? '<button class="sm primary" data-inst>Installieren</button>' : ""}${x.status === "fehler" ? '<button class="sm" data-log>Log</button>' : ""}<button class="sm danger" data-sdel>Löschen</button></td></tr>`).join("")}</tbody></table>`
        : '<div class="muted small">Noch nichts signiert. Auf der App-Seite bei einem Build auf „Installieren“ tippen.</div>'}
      <div class="muted small" style="margin-top:10px">Pro App und Zertifikat wird nur die neueste signierte Kopie aufbewahrt.</div></div>`;

  tweakPanel($("#tweakpanel")).catch((e) => toast(e.message, true));
  $("#addcert").onclick = () => modal(`<h2>Signier-Zertifikat hinzufügen</h2><div class="form">
      <div class="full"><label>Name (optional)</label><input name="name" placeholder="z. B. Developer Marc"></div>
      <div class="full"><label>Zertifikat (.p12)</label><input type="file" name="p12" accept=".p12,.pfx,application/x-pkcs12" required></div>
      <div class="full"><label>Passwort der .p12</label><input type="password" name="password" autocomplete="off"></div>
      <div class="full"><label>Provisioning-Profil (.mobileprovision)</label><input type="file" name="profile" accept=".mobileprovision" required></div></div>
      <div class="row" style="margin-top:16px"><button class="primary">Prüfen &amp; speichern</button><button value="cancel">Abbrechen</button></div>`,
    async (f) => { await api("POST", "/certs", f); toast("Zertifikat gespeichert"); renderSigning(); });
  $("#refreshdev").onclick = guard(() => loadSigningDevices(true));
  loadSigningDevices(false);
  $$("tr[data-id]").forEach((tr) => {
    const id = tr.dataset.id;
    $("[data-def]", tr)?.addEventListener("click", guard(async () => { await api("PATCH", `/certs/${id}`, { is_default: true }); renderSigning(); }));
    $("[data-adapt]", tr)?.addEventListener("change", guard(async (e) => { await api("PATCH", `/certs/${id}`, { adapt_bundle_id: e.target.checked }); toast("Gespeichert – gilt fürs nächste Signieren"); }));
    $("[data-del]", tr).onclick = guard(async () => { if (!confirm("Zertifikat und alle damit signierten IPAs löschen?")) return; await api("DELETE", `/certs/${id}`); renderSigning(); });
  });
  $$("tr[data-sid]").forEach((tr) => {
    const x = signed.find((y) => String(y.id) === tr.dataset.sid);
    $("[data-inst]", tr)?.addEventListener("click", guard(async () => {
      const form = modal(`<h2>${esc(x.app_name)} ${esc(x.version)} installieren</h2><div id="sa" class="stack"></div><div class="row" style="margin-top:16px"><button value="cancel">Schließen</button></div>`);
      const el = $("#sa", form); el.innerHTML = await signedActions(x); bindSignedActions(el, x);
    }));
    $("[data-log]", tr)?.addEventListener("click", guard(async () => {
      const d = await api("GET", `/signed/${x.id}?log=1`);
      modal(`<h2>zsign-Log</h2><pre class="mono small" style="max-height:50vh;overflow:auto;white-space:pre-wrap">${esc(d.log || d.error)}</pre><div class="row"><button value="cancel">Schließen</button></div>`);
    }));
    $("[data-sdel]", tr).onclick = guard(async () => { await api("DELETE", `/signed/${x.id}`); renderSigning(); });
  });
}

// -------------------------------------------------------------- pairing --
const pairKind = { lockdown: "Pairing-Datei", rp: "RPPairing" };

async function pairingJob(jid, title, hint = "") {
  const form = modal(`<h2>${esc(title)}</h2>${hint ? `<div class="muted small" style="margin-bottom:8px">${hint}</div>` : ""}
    <div id="pjpin" hidden style="text-align:center;margin:12px 0"><div class="muted small">PIN am iPhone eingeben</div>
      <div class="mono" style="font-size:2.4em;letter-spacing:.25em;font-weight:600" id="pjpinv"></div></div>
    <div id="pjin" hidden class="row" style="margin:10px 0"><input name="pin" inputmode="numeric" autocomplete="one-time-code" placeholder="PIN vom Apple TV" style="width:170px"><button type="button" class="primary sm" id="pjsend">Senden</button></div>
    <div id="pjlog" class="small mono" style="white-space:pre-wrap;min-height:60px"></div>
    <div class="row" style="margin-top:16px"><button value="cancel" id="pjclose">Abbrechen</button></div>`);
  let done = false;
  $("#pjsend", form).onclick = guard(async () => { await api("POST", `/pairing/jobs/${jid}/pin`, { pin: form.pin.value }); form.pin.value = ""; });
  form.pin.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); $("#pjsend", form).click(); } });
  $("#pjclose", form).addEventListener("click", () => { if (!done) api("DELETE", `/pairing/jobs/${jid}`).catch(() => {}); });
  for (;;) {
    const j = await api("GET", `/pairing/jobs/${jid}`);
    $("#pjlog", form).textContent = j.log.join("\n") + (j.status === "läuft" ? "\n…" : "");
    $("#pjpin", form).hidden = !(j.pin && j.status === "läuft");
    $("#pjpinv", form).textContent = j.pin || "";
    const wantPin = !!(j.need_pin && j.status === "läuft");
    if (wantPin && $("#pjin", form).hidden) setTimeout(() => form.pin.focus(), 50);
    $("#pjin", form).hidden = !wantPin;
    if (j.status !== "läuft") {
      done = true; $("#pjclose", form).textContent = "Schließen";
      if (j.status === "fertig") { toast("Pairing-Datei erstellt"); $("#modal").close(); }
      else if (j.status === "fehler") $("#pjlog", form).textContent += `\n\nFehler: ${j.error}`;
      return j;
    }
    if (!$("#modal").open) return j;
    await new Promise((r) => setTimeout(r, 1000));
  }
}

async function renderPairing() {
  const st = await api("GET", "/pairing");
  view.innerHTML = `<div class="head"><div><h1>Pairing-Dateien</h1>
      <div class="muted">Für StikDebug, SideStore, Feather &amp; Co.: iPhone per USB an den Server, Datei laden oder direkt in die App schreiben – später per WLAN prüfen und erneuern.</div></div></div>
    ${!st.available ? '<div class="panel"><span class="badge err">ipas-pair fehlt</span> Das Docker-Image ab Version 0.7 enthält das Pairing-Werkzeug. Bitte Image aktualisieren.</div>' : ""}

    <div class="panel"><div class="row spread"><h2>Per USB erzeugen</h2><button class="sm" id="prefresh">Aktualisieren</button></div>
      <div id="pusb"><div class="muted small">Suche Geräte …</div></div></div>

    <div class="panel"><h2>Gespeicherte Pairing-Dateien</h2>
      ${st.pairings.length ? `<table><tbody>${st.pairings.map((p) => `<tr data-pid="${p.id}">
          <td><b>${esc(p.name || p.udid)}</b> <span class="badge ${p.kind === "rp" ? "upload" : "release"}">${pairKind[p.kind]}</span>${p.device_class === "appletv" ? ' <span class="badge">Apple TV</span>' : ""}
            <div class="muted small">${p.ios ? (p.device_class === "appletv" ? "tvOS " : "iOS ") + esc(p.ios) + " · " : ""}${p.ip ? "WLAN " + esc(p.ip) + " · " : ""}geprüft ${fmtDate(p.verified_at)}${p.kind === "lockdown" ? (p.wifi_debugging ? " · WLAN-Debugging an" : "") : ""}</div>
            <div class="muted small mono" style="user-select:all">UDID ${esc(p.udid)}</div>
            ${p.watches.map((w) => `<div class="small" style="margin-top:6px"><b>${esc(w.name || "Apple Watch")}</b> <span class="muted">${esc([w.model, w.os && "watchOS " + w.os].filter(Boolean).join(" · "))}</span>
              <div class="row"><span class="muted mono" style="user-select:all;overflow-wrap:anywhere">UDID ${esc(w.udid)}</span><button class="sm" data-copy="${esc(w.udid)}">Kopieren</button></div></div>`).join("")}
            ${p.watches_error ? `<div class="muted small">Apple Watch nicht abrufbar: ${esc(p.watches_error)}</div>` : p.watches_checked_at && !p.watches.length ? '<div class="muted small">Keine Apple Watch gekoppelt</div>' : ""}
            ${p.targets.length ? `<div class="muted small">In: ${p.targets.map((t) => esc(t.name || t.bundle_id)).join(", ")}</div>` : ""}
            ${p.last_error ? `<div class="small"><span class="badge err">Fehler</span> ${esc(p.last_error)}</div>` : ""}</td>
          <td class="row" style="justify-content:flex-end;flex-wrap:wrap">
            <a class="btn sm" href="/api/v1/pairing/${p.id}/file" download="${esc(p.filename)}">Laden</a>
            ${p.device_class === "appletv" ? '<button class="sm primary" data-tvapps>Installierte Apps</button>' : '<button class="sm primary" data-push>In App schreiben</button>'}
            <button class="sm" data-verify>WLAN prüfen</button>
            ${p.targets.length ? '<button class="sm" data-renew title="Per WLAN prüfen und erneut in alle Apps schreiben">WLAN erneuern</button>' : ""}
            <button class="sm danger" data-pdel>Löschen</button></td></tr>`).join("")}</tbody></table>`
        : '<div class="muted small">Noch keine. Oben ein per USB angeschlossenes iPhone wählen.</div>'}
      <div class="muted small" style="margin-top:10px">Die Dateien liegen verschlüsselt auf deinem Server – sie werden für Prüfen/Erneuern per WLAN gebraucht. Wer eine Pairing-Datei hat, kann das iPhone fernsteuern: nicht weitergeben.</div></div>

    <div class="panel stack"><h2>Apple TV koppeln</h2>
      <div class="muted small">Am Apple TV: Einstellungen → Fernbedienungen und Geräte → Fernbedienungs-App und Geräte (Kopplungsmodus). Dann hier suchen, das Apple TV wählen und die PIN eingeben, die der Fernseher zeigt. Nach einem tvOS-Update ist meist eine neue Kopplung nötig. Braucht <code>network_mode: host</code>.</div>
      <div class="row"><button class="sm" id="atvdisc">Apple TV suchen</button></div><div id="atvres"></div></div>

    <div class="panel stack"><h2>Koppeln über WLAN (iOS 27+)</h2>
      <div class="muted small">Ganz ohne Kabel: Der Server meldet sich im WLAN als Computer „${esc(st.host_name)}“. Am iPhone (entsperrt, gleiches WLAN) die Kopplung mit „${esc(st.host_name)}“ auswählen, dann die PIN eingeben, die hier erscheint.
        Braucht <code>network_mode: host</code> für den Container. Ältere iOS-Versionen: einmal per USB koppeln, danach geht Prüfen/Erneuern per WLAN.</div>
      <div class="row"><button class="primary sm" id="pwstart">WLAN-Kopplung starten</button></div></div>`;

  $("#prefresh").onclick = guard(() => loadPairingDevices(true));
  loadPairingDevices(false);
  $$("tr[data-pid]").forEach((tr) => {
    const p = st.pairings.find((x) => String(x.id) === tr.dataset.pid);
    $("[data-pdel]", tr).onclick = guard(async () => { if (!confirm("Pairing-Datei löschen?")) return; await api("DELETE", `/pairing/${p.id}`); renderPairing(); });
    $("[data-verify]", tr).onclick = guard(async () => {
      toast("Suche iPhone im WLAN …");
      try { const r = await api("POST", `/pairing/${p.id}/verify`, {}); toast(`OK – ${r.device?.DeviceName || ""} unter ${r.ip}`); }
      finally { renderPairing(); }
    });
    $("[data-renew]", tr)?.addEventListener("click", guard(async () => {
      toast("Erneuere per WLAN …");
      try {
        const r = await api("POST", `/pairing/${p.id}/renew`, {});
        const bad = r.targets.filter((t) => !t.ok);
        toast(bad.length ? `Fehler bei ${bad.map((t) => t.name || t.bundle_id).join(", ")}: ${bad[0].error}` : `Erneuert (${r.targets.length} App${r.targets.length === 1 ? "" : "s"})`, !!bad.length);
      } finally { renderPairing(); }
    }));
    $("[data-push]", tr)?.addEventListener("click", guard(() => pairingPushDialog(p)));
    $("[data-tvapps]", tr)?.addEventListener("click", guard(() => tvAppsDialog(p)));
  });
  $("#atvdisc").onclick = guard(async () => {
    $("#atvres").innerHTML = '<div class="muted small">Suche …</div>';
    const { services } = await api("GET", "/pairing/discover?timeout=6");
    const tvs = services.filter((x) => x.type === "remotepairing-manual-pairing");
    $("#atvres").innerHTML = tvs.length ? `<table><tbody>${tvs.map((x, i) => `<tr><td><b>${esc(x.txt?.name || x.host.replace(/\.local\.?$/, ""))}</b><div class="muted small mono">${esc((x.ipv4[0] || x.addresses[0] || "") + ":" + x.port)}</div></td>
        <td style="text-align:right"><button class="sm primary" data-atv="${i}">Koppeln</button></td></tr>`).join("")}</tbody></table>`
      : `<div class="muted small">Kein Apple TV im Kopplungsmodus gefunden. Ist der Bildschirm „Fernbedienungs-App und Geräte“ am Apple TV offen?${services.length ? "" : " (Ohne network_mode: host sieht der Container kein mDNS.)"}</div>`;
    $$("[data-atv]", $("#atvres")).forEach((b) => b.addEventListener("click", guard(async () => {
      const x = tvs[+b.dataset.atv];
      const { job } = await api("POST", "/pairing/atv", { ip: x.ipv4[0] || x.addresses[0], port: x.port });
      const j = await pairingJob(job, "Apple TV koppeln", "Die PIN erscheint gleich auf dem Fernseher.");
      if (j.status === "fertig") renderPairing();
    })));
  });
  $("#pwstart").onclick = guard(async () => {
    const { job } = await api("POST", "/pairing/wifi", {});
    const j = await pairingJob(job, "Über WLAN koppeln", `Am iPhone „${esc(st.host_name)}“ zum Koppeln wählen. Wartet bis zu 5 Minuten.`);
    if (j.status === "fertig") renderPairing();
  });
}

async function loadPairingDevices(refresh) {
  const box = $("#pusb");
  if (!box) return;
  if (refresh) box.innerHTML = '<div class="muted small">Suche Geräte …</div>';
  const devs = await fetchDevices(refresh);
  if (!$("#pusb")) return;
  const usb = devs.devices.filter((d) => d.connection === "usb");
  box.innerHTML = devs.usbmuxd_error ? usbmuxdHint(devs) : (usb.length ? `<table><tbody>${usb.map((d) => `<tr data-udid="${esc(d.udid)}"><td><b>${esc(d.name || "Unbekanntes Gerät")}</b><div class="muted small mono">${esc(d.udid)}</div></td>
          <td class="small">${d.ios ? "iOS " + esc(d.ios) : ""} ${esc(d.model)}</td>
          <td class="row" style="justify-content:flex-end">${d.paired
            ? `<button class="sm primary" data-mk="lockdown">Pairing-Datei</button><button class="sm" data-mk="rp" title="Neues Format (iOS 17.4+), u. a. für StikDebug, Feather, SideStore">RPPairing</button>`
            : '<button class="sm primary" data-pair>Koppeln</button>'}</td></tr>`).join("")}</tbody></table>
        <label class="check small" style="margin-top:8px"><input type="checkbox" id="pwifi" checked> WLAN-Debugging einschalten (nötig, damit StikDebug &amp; Co. ohne Kabel arbeiten)</label>`
        : `<div class="muted small">Kein iPhone per USB gefunden. Anschließen, entsperren, „Vertrauen“ antippen.${devs.usbmuxd ? "" : " (usbmuxd ist nicht eingebunden – siehe Signieren &amp; Installieren)"}</div>`);
  $$("tr[data-udid]", box).forEach((tr) => {
    const udid = tr.dataset.udid;
    $("[data-pair]", tr)?.addEventListener("click", guard(async () => {
      toast("Bitte auf dem iPhone „Vertrauen“ antippen …");
      const r = await fetch(`/api/v1/devices/${encodeURIComponent(udid)}/pair`, { method: "POST", headers: { "X-Requested-With": "ipa-source" } });
      const d = await r.json(); toast(d.message || d?.error?.message, !d.ok); loadPairingDevices(true);
    }));
    $$("[data-mk]", tr).forEach((b) => b.addEventListener("click", guard(async () => {
      const { job } = await api("POST", "/pairing/usb", { udid, kind: b.dataset.mk, wifi: $("#pwifi")?.checked ?? true });
      const j = await pairingJob(job, b.dataset.mk === "rp" ? "RPPairing erzeugen" : "Pairing-Datei erzeugen");
      if (j.status === "fertig") renderPairing();
    })));
  });
}

async function tvAppsDialog(p) {
  const form = modal(`<h2>Apps auf ${esc(p.name || "Apple TV")}</h2>
    <div class="row spread"><span class="muted small" id="tvinfo"></span><button type="button" class="sm" id="tvload">Neu laden</button></div>
    <div id="tvlist" style="margin-top:10px"></div>
    <div class="row" style="margin-top:16px"><button value="cancel">Schließen</button></div>`);
  const base = `/pairing/${p.id}/installed`;
  const lib = Object.fromEntries((await api("GET", "/apps")).apps.map((a) => [a.id, a]));
  const ver = (x) => esc(x.version) + (x.build && x.build !== x.version ? ` (${esc(x.build)})` : "");
  const show = (d) => {
    $("#tvinfo", form).textContent = d.checked_at ? `Gelesen ${fmtDate(d.checked_at)}` : "Noch nicht gelesen";
    $("#tvlist", form).innerHTML = d.apps.length ? `<table><tbody>${d.apps.map((a, i) => `<tr>
        <td><div class="row" style="flex-wrap:nowrap">${a.app_id ? `<img class="icon tv" src="${esc(lib[a.app_id]?.icon || "/default-icon.png")}" alt="">` : ""}<div>
          <b>${esc(a.name)}</b> ${a.update ? '<span class="badge release">Update</span>' : a.app_id ? '<span class="badge">aktuell</span>' : ""}
          <div class="small">${ver(a)}${a.update ? ` → ${ver({ version: a.latest.version, build: a.latest.build_version })}` : ""}</div>
          <div class="muted small mono">${esc(a.bundle_id)}</div>
          ${a.origin ? `<div class="muted small">${a.origin.method === "cert" ? "Zertifikat" : "Apple-ID"} ${esc(a.origin.label)}</div>` : ""}</div></div></td>
        <td><div class="row" style="justify-content:flex-end">${a.update ? `<button type="button" class="sm primary" data-up="${i}">Aktualisieren</button>` : ""}<button type="button" class="sm danger" data-rm="${i}">Deinstallieren</button></div></td></tr>`).join("")}</tbody></table>`
      : `<div class="muted small">${d.checked_at ? "Keine selbst installierten Apps." : ""}</div>`;
    $$("[data-up]", form).forEach((b) => (b.onclick = guard(async () => {
      const a = d.apps[+b.dataset.up];
      if (!a.origin) {            // not installed by us (or before 0.14): ask once how to sign
        const app = await api("GET", `/apps/${a.app_id}`);
        return appleTvDialog(app.builds.find((x) => x.id === a.latest.id), app, p.id);
      }
      const { job } = await api("POST", base + "/update", { bundle_id: a.bundle_id });
      await appleJob(job, `${a.name} aktualisieren`);
    })));
    $$("[data-rm]", form).forEach((b) => (b.onclick = guard(async () => {
      const a = d.apps[+b.dataset.rm];
      if (!confirm(`„${a.name}“ vom Apple TV deinstallieren? Die Daten der App werden dabei gelöscht.`)) return;
      b.disabled = true; b.textContent = "Entferne …";
      try { show(await api("POST", base + "/uninstall", { bundle_id: a.bundle_id })); toast(`${a.name} deinstalliert`); }
      catch (e) { b.disabled = false; b.textContent = "Deinstallieren"; throw e; }
    })));
  };
  const load = async () => {
    const b = $("#tvload", form);
    b.disabled = true; b.textContent = "Lese …";
    try { show(await api("POST", base, {})); }
    catch (e) { $("#tvinfo", form).innerHTML = `<span class="badge err">Fehler</span> ${esc(e.message)}`; }
    finally { b.disabled = false; b.textContent = "Neu laden"; }
  };
  $("#tvload", form).onclick = load;
  const d = await api("GET", base);
  show(d);
  if (!d.checked_at) load();
}

async function pairingPushDialog(p) {
  const form = modal(`<h2>In App schreiben</h2>
    <div class="row"><label class="check"><input type="radio" name="via" value="usb" checked> per USB</label><label class="check"><input type="radio" name="via" value="wifi"> per WLAN</label>
      <label class="check small"><input type="checkbox" name="all"> alle Apps zeigen</label><button type="button" class="sm" id="pload">Apps laden</button></div>
    <div id="papps" class="stack" style="margin-top:10px"><div class="muted small">Apps vom iPhone laden …</div></div>
    <div class="row" style="margin-top:16px"><button value="cancel">Schließen</button></div>`);
  const load = guard(async () => {
    const via = form.via.value;
    $("#papps", form).innerHTML = '<div class="muted small">Lade Apps …</div>';
    let list;
    try { list = (await api("GET", `/pairing/${p.id}/apps?via=${via}${form.all.checked ? "&all=1" : ""}`)).apps; }
    catch (e) { $("#papps", form).innerHTML = `<div class="small"><span class="badge err">Fehler</span> ${esc(e.message)}</div>`; return; }
    $("#papps", form).innerHTML = list.length ? `<table><tbody>${list.map((a, i) => `<tr><td><b>${esc(a.name || a.bundle_name)}</b> ${esc(a.version)}<div class="muted small mono">${esc(a.bundle_id)}</div></td>
        <td><input data-path="${i}" value="${esc(a.path || "pairingFile.plist")}" class="mono small" style="width:220px"></td>
        <td style="text-align:right"><button type="button" class="sm primary" data-w="${i}">Schreiben</button></td></tr>`).join("")}</tbody></table>`
      : `<div class="muted small">Keine passende App gefunden (${p.kind === "rp" ? "RPPairing" : "Lockdown"}: ${esc(st_apps(p.kind))}). „alle Apps zeigen“ für eigene Ziele.</div>`;
    $$("[data-w]", form).forEach((b) => b.addEventListener("click", guard(async () => {
      const a = list[+b.dataset.w];
      await api("POST", `/pairing/${p.id}/push`, { bundle_id: a.bundle_id, path: $(`[data-path="${b.dataset.w}"]`, form).value, via: form.via.value, name: a.name || a.bundle_name });
      toast(`In ${a.name || a.bundle_name} geschrieben – App neu starten`); b.textContent = "✓";
    })));
  });
  $("#pload", form).onclick = load;
  form.all.onchange = load;
  $$('input[name="via"]', form).forEach((r) => (r.onchange = load));
  load();
}
const st_apps = (kind) => (kind === "rp" ? "StikDebug, Feather, SideStore, LiveContainer, …" : "StikDebug, SideStore, Feather, LiveContainer, …");

// ------------------------------------------------------------ Apple-ID --
async function appleJob(jid, title) {
  const form = modal(`<h2>${esc(title)}</h2>
    <div id="ajbar" hidden><progress max="100" value="0" style="width:100%"></progress></div>
    <div id="aj2fa" hidden class="stack" style="margin:10px 0">
      <div class="small" id="aj2msg"></div>
      <div class="row"><input name="code" inputmode="numeric" autocomplete="one-time-code" placeholder="6-stelliger Code" style="width:170px">
        <button type="button" class="primary sm" id="ajsend">Senden</button></div>
      <div class="row small" id="ajalt"></div></div>
    <div id="ajlog" class="small mono" style="white-space:pre-wrap;min-height:60px;max-height:40vh;overflow:auto"></div>
    <div class="row" style="margin-top:16px"><button value="cancel" id="ajclose">Abbrechen</button></div>`);
  let done = false;
  const send = (r) => api("POST", `/appleid/jobs/${jid}/answer`, { response: r }).then(() => { $("#aj2fa", form).hidden = true; }, (e) => toast(e.message, true));
  $("#ajsend", form).onclick = () => { const c = form.code.value.replace(/\D/g, ""); if (c) { send(c); form.code.value = ""; } };
  form.code.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); $("#ajsend", form).click(); } });
  $("#ajclose", form).addEventListener("click", () => { if (!done) api("DELETE", `/appleid/jobs/${jid}`).catch(() => {}); });
  let shown2fa = "";
  for (;;) {
    const j = await api("GET", `/appleid/jobs/${jid}`);
    $("#ajlog", form).textContent = j.log.join("\n") + (j.status === "läuft" ? "\n…" : "");
    $("#ajlog", form).scrollTop = 1e9;
    const bar = $("#ajbar", form);
    bar.hidden = j.progress == null || j.status !== "läuft";
    if (j.progress != null) $("progress", bar).value = j.progress;
    const t = j.need_2fa;
    $("#aj2fa", form).hidden = !t;
    if (t && JSON.stringify(t) !== shown2fa) {
      shown2fa = JSON.stringify(t);
      $("#aj2msg", form).innerHTML = `<b>Zwei-Faktor-Code</b> – ${esc(t.message || "")}${t.last_error ? `<div class="small"><span class="badge err">Fehler</span> ${esc(t.last_error)}</div>` : ""}`;
      $("#ajalt", form).innerHTML = `<button type="button" class="sm" data-r="devices">An Apple-Geräte senden</button>
        ${(t.numbers || []).map((n) => `<button type="button" class="sm" data-r="sms:${n.id}">SMS an ${esc(n.number)}</button>`).join("")}
        ${t.unknown ? "" : '<button type="button" class="sm" data-r="resend">Neu senden</button>'}`;
      $$("[data-r]", form).forEach((b) => (b.onclick = () => send(b.dataset.r)));
      form.code.focus();
    }
    if (j.status !== "läuft") {
      done = true; $("#ajclose", form).textContent = "Schließen";
      if (j.status === "fertig") { toast("Fertig"); $("#modal").close(); }
      else if (j.status === "fehler") {
        $("#ajlog", form).textContent += `\n\nFehler: ${j.error}`;
        if (/Zertifikatsplätze/.test(j.error) && j.account_id) {
          const b = document.createElement("button");
          b.type = "button"; b.className = "primary"; b.textContent = "Zertifikate verwalten";
          b.onclick = guard(() => appleCerts(j.account_id));
          $("#ajclose", form).before(b);
        }
      }
      return j;
    }
    if (!$("#modal").open) return j;
    await sleep(1000);
  }
}

const devOptions = (devs) =>
  devs.map((d) => `<option value="${d.pairing_id}" data-udid="${esc(d.udid)}">${esc(d.name || d.udid)}${d.ios ? " (iOS " + esc(d.ios) + ")" : ""}${d.device_class === "appletv" ? " · Apple TV" : d.kinds.includes("lockdown") ? "" : " · RPPairing"}</option>`).join("")
  + '<option value="0">Anderes iPhone (nur Safari, UDID eingeben)</option>';

const viaRadios = (hasDevs) => `<div class="row">
    <label class="check"><input type="radio" name="via" value="wifi" ${hasDevs ? "checked" : "disabled"}> per WLAN</label>
    <label class="check"><input type="radio" name="via" value="usb" ${hasDevs ? "" : "disabled"}> per USB</label>
    <label class="check"><input type="radio" name="via" value="safari" ${hasDevs ? "" : "checked"}> per Safari</label>
    <label class="check"><input type="checkbox" name="auto" checked> automatisch erneuern</label></div>
  <div class="muted small" data-safari-hint hidden>Der Server signiert nur und zeigt einen Installationslink. Den auf dem iPhone in Safari öffnen. Ob iOS Apps vom kostenlosen Konto so annimmt, ist nicht garantiert – einfach ausprobieren. Keine automatische Erneuerung.</div>`;

function bindVia(form) {
  const sync = () => {
    const safari = form.via.value === "safari";
    const other = form.pairing.value === "0";
    if (other && !safari) { form.querySelector('input[value="safari"]').checked = true; return sync(); }
    $$('input[name="via"]', form).forEach((r) => { if (r.value !== "safari") r.disabled = other; });
    form.udid.hidden = !other; form.udid.required = other;
    form.auto.parentElement.hidden = safari;
    $("[data-safari-hint]", form).hidden = !safari;
  };
  $$('input[name="via"]', form).forEach((r) => (r.onchange = sync));
  form.pairing.onchange = sync;
  sync();
}

function showOta(j) {
  const url = j && j.status === "fertig" && j.result && j.result.ota_url;
  if (!url) return;
  const full = location.origin + url;
  modal(`<h2>Per Safari installieren</h2>
    <p>Diesen Link auf dem iPhone in <b>Safari</b> öffnen und „Installieren“ tippen:</p>
    <p><a class="btn primary" href="${esc(url)}" target="_blank">Installationsseite öffnen</a></p>
    <div class="row"><input class="mono small" value="${esc(full)}" readonly style="flex:1" onclick="this.select()"><button type="button" class="sm" id="otacopy">Kopieren</button></div>
    <div class="muted small" style="margin-top:8px">Danach: Einstellungen → Allgemein → VPN &amp; Geräteverwaltung → der Apple-ID vertrauen.</div>
    <div class="row" style="margin-top:16px"><button value="cancel">Schließen</button></div>`);
  $("#otacopy").onclick = () => navigator.clipboard?.writeText(full).then(() => toast("Link kopiert"));
}

async function startAppleInstall(form, source) {
  const body = { pairing_id: +form.pairing.value, source, via: form.via.value, auto_refresh: form.auto.checked };
  if (form.pairing.value === "0") body.udid = form.udid.value.trim();
  const { job } = await api("POST", `/appleid/${form.account.value}/install`, body);
  const j = await appleJob(job, form.via.value === "safari" ? "Signieren" : "Installieren");
  showOta(j);
  return j;
}

async function appleCerts(aid) {
  const { job } = await api("POST", `/appleid/${aid}/certs`, {});
  const j = await appleJob(job, "Zertifikate abrufen");
  if (j.status !== "fertig") return;
  const certs = j.result.certs;
  const form = modal(`<h2>Entwicklerzertifikate</h2>
    <div class="muted small">Ein kostenloses Konto hat nur wenige Plätze. Widerrufen macht alle Apps unbrauchbar, die mit diesem Zertifikat signiert sind (sie starten nicht mehr) – bei Zertifikaten eines Tools, das du nicht mehr nutzt, ist das egal.</div>
    ${certs.length ? `<table style="margin-top:10px"><tbody>${certs.map((c, i) => `<tr><td><label class="check"><input type="checkbox" data-i="${i}"></label></td>
      <td><b>${esc(c.machine_name || "unbekannter Rechner")}</b> ${c.own ? '<span class="badge release">ipa-source</span>' : ""}
        <div class="muted small mono">${esc(c.serial || "")}</div>
        <div class="muted small">${esc(c.name || "")}${c.expires ? " · läuft ab " + fmtDate(c.expires) : ""}${c.status ? " · " + esc(c.status) : ""}</div></td></tr>`).join("")}</tbody></table>`
      : '<div class="muted small" style="margin-top:10px">Keine Zertifikate vorhanden.</div>'}
    <div class="row" style="margin-top:16px"><button type="button" class="danger" id="crev" disabled>Ausgewählte widerrufen</button><button value="cancel">Schließen</button></div>`);
  const sel = () => $$("[data-i]", form).filter((x) => x.checked).map((x) => certs[+x.dataset.i]);
  $$("[data-i]", form).forEach((x) => (x.onchange = () => ($("#crev", form).disabled = !sel().length)));
  $("#crev", form).onclick = guard(async () => {
    const chosen = sel();
    const foreign = chosen.filter((c) => !c.own).map((c) => c.machine_name || c.serial);
    if (!confirm(`${chosen.length} Zertifikat(e) widerrufen?${foreign.length ? `\n\nNicht von ipa-source: ${foreign.join(", ")}. Apps, die damit signiert sind, starten danach nicht mehr.` : ""}`)) return;
    const { job: rj } = await api("POST", `/appleid/${aid}/revoke`, { serials: chosen.map((c) => c.serial) });
    const r = await appleJob(rj, "Widerrufen");
    if (r.status === "fertig") toast("Widerrufen – jetzt erneut installieren");
  });
}

async function appleTvDialog(b, a, pairingId) {
  const [st, cs] = await Promise.all([api("GET", "/appleid"), api("GET", "/certs")]);
  const tvs = st.devices.filter((d) => d.device_class === "appletv");
  if (!tvs.length) { toast("Zuerst unter „Pairing-Dateien“ ein Apple TV koppeln", true); return; }
  const tvCerts = cs.certs.filter((c) => (c.platforms || []).includes("tvos") && !c.expired);
  const form = modal(`<h2>${esc(a.name)} ${esc(b.version)} auf Apple TV</h2>
    <div class="stack">
      <label>Apple TV <select name="pairing">${tvs.map((d) => `<option value="${d.pairing_id}">${esc(d.name || d.udid)}${d.ios ? " (tvOS " + esc(d.ios) + ")" : ""}</option>`).join("")}</select></label>
      <div class="row"><label class="check"><input type="radio" name="method" value="appleid" ${st.accounts.length ? "checked" : "disabled"}> mit Apple-ID</label>
        <label class="check"><input type="radio" name="method" value="cert" ${tvCerts.length ? (st.accounts.length ? "" : "checked") : "disabled"}> mit eigenem Zertifikat</label></div>
      <label data-m="appleid">Account <select name="account">${st.accounts.map((x) => `<option value="${x.id}">${esc(x.email)}</option>`).join("")}</select></label>
      <label class="check" data-m="appleid"><input type="checkbox" name="auto" checked> automatisch erneuern (7 Tage)</label>
      <label data-m="cert" hidden>Zertifikat <select name="cert">${tvCerts.map((c) => `<option value="${c.id}">${esc(c.name)} · ${esc(c.profile_name)}</option>`).join("")}</select></label>
      <div class="muted small">${!st.accounts.length && !tvCerts.length ? '<span class="badge err">Fehlt</span> Weder Apple-ID noch Zertifikat mit tvOS-Profil vorhanden.' :
        "Apple-ID: kostenloses Konto, höchstens 3 Apps gleichzeitig (zusammen mit dem iPhone). Zertifikat: braucht ein tvOS-Provisioning-Profil."}</div></div>
    <div class="row" style="margin-top:16px"><button type="button" class="primary" id="tvgo" ${!st.accounts.length && !tvCerts.length ? "disabled" : ""}>Installieren</button><button value="cancel">Abbrechen</button></div>`);
  if (pairingId) form.pairing.value = pairingId;
  const sync = () => { const m = form.method.value; $$("[data-m]", form).forEach((el) => (el.hidden = el.dataset.m !== m)); };
  $$('input[name="method"]', form).forEach((r) => (r.onchange = sync)); sync();
  $("#tvgo", form).onclick = guard(async () => {
    const body = { build_id: b.id, pairing_id: +form.pairing.value, method: form.method.value,
      account_id: +(form.account?.value || 0), cert_id: +(form.cert?.value || 0), auto_refresh: form.auto.checked };
    $("#modal").close();
    const { job } = await api("POST", "/appletv/install", body);
    await appleJob(job, "Auf Apple TV installieren");
  });
}

async function appleBuildDialog(b, a) {
  const st = await api("GET", "/appleid");
  if (!st.accounts.length) { toast("Zuerst unter „Apple-ID-Installation“ einen Account anmelden", true); return; }
  const form = modal(`<h2>${esc(a.name)} ${esc(b.version)} mit Apple-ID</h2>
    <div class="stack"><label>Account <select name="account">${st.accounts.map((x) => `<option value="${x.id}">${esc(x.email)}</option>`).join("")}</select></label>
      <label>iPhone <select name="pairing">${devOptions(st.devices)}</select></label>
      <input name="udid" placeholder="UDID des iPhones" hidden class="mono">
      ${viaRadios(st.devices.length)}
      <div class="muted small">Kostenloses Konto: 7 Tage gültig, höchstens 3 Apps gleichzeitig. Die Bundle-ID bekommt die Team-ID angehängt.</div></div>
    <div class="row" style="margin-top:16px"><button type="button" class="primary" id="abgo">Installieren</button><button value="cancel">Abbrechen</button></div>`);
  bindVia(form);
  $("#abgo", form).onclick = guard(async () => {
    if (form.pairing.value === "0" && !form.udid.value.trim()) { form.udid.focus(); return; }
    $("#modal").close();
    await startAppleInstall(form, { kind: "build", build_id: b.id });
  });
  return form;
}

const daysLeft = (iso) => (iso ? Math.round((new Date(iso) - Date.now()) / 864e5 * 10) / 10 : null);

async function renderAppleId() {
  const st = await api("GET", "/appleid");
  const devs = st.devices;
  view.innerHTML = `<div class="head"><div><h1>Apple-ID-Installation</h1>
      <div class="muted">LiveContainer + SideStore oder eigene Apps mit einer (Zweit-)Apple-ID signieren und per WLAN aufs iPhone bringen – wie iloader, nur vom Server. Kostenloses Konto: 7 Tage gültig, höchstens 3 Apps, der Server erneuert automatisch.</div></div></div>
    ${!st.available ? '<div class="panel"><span class="badge err">ipas-sideload fehlt</span> Bitte Docker-Image aktualisieren.</div>' : ""}
    ${st.anisette_ok ? `<div class="muted small" style="margin:-6px 0 10px">Anisette: <code>${esc(st.anisette_url)}</code>${st.anisette_mac ? ' <span class="badge release">eigener Mac</span>' : ""}</div>` : ""}
    ${!st.anisette_ok ? `<div class="panel"><span class="badge err">Anisette</span> Anisette-Server unter <code>${esc(st.anisette_url)}</code> nicht erreichbar. <code>ANISETTE_URL</code> auf deinen Mac-Anisette-Server (siehe <code>mac-anisette/</code>) oder einen öffentlichen Mac-Server wie <code>https://mac-ani.jkcoxson.com</code> setzen.</div>` : ""}

    <div class="panel stack"><h2>Apple-Accounts</h2>
      ${st.accounts.length ? `<table><tbody>${st.accounts.map((a) => `<tr data-aid="${a.id}"><td><b>${esc(a.email)}</b>${a.name ? ` · ${esc(a.name)}` : ""}
          <div class="muted small">${a.team_id ? `Team ${esc(a.team_name || "")} (${esc(a.team_id)}) · ` : ""}angemeldet ${fmtDate(a.last_login)}</div>
          ${a.last_error ? `<div class="small"><span class="badge err">Fehler</span> ${esc(a.last_error)}</div>` : ""}</td>
        <td class="row" style="justify-content:flex-end"><button class="sm" data-certs>Zertifikate</button><button class="sm" data-relogin>Neu anmelden</button><button class="sm danger" data-adel>Entfernen</button></td></tr>`).join("")}</tbody></table>` : '<div class="muted small">Noch kein Account.</div>'}
      <form class="row" id="aform"><input name="email" type="email" autocomplete="username" placeholder="Apple-ID (E-Mail)" required style="width:240px">
        <input name="password" type="password" autocomplete="current-password" placeholder="Passwort" required style="width:180px"><button class="primary sm">Anmelden</button></form>
      <div class="muted small">Am besten eine Zweit-Apple-ID. Das Passwort wird verschlüsselt gespeichert, damit die wöchentliche Erneuerung ohne dich läuft. Beim ersten Mal fragt Apple einen Zwei-Faktor-Code ab.</div></div>

    <div class="panel stack"><h2>Installieren</h2>
      ${!st.accounts.length ? '<div class="muted small">Zuerst oben einen Apple-Account anmelden.</div>'
        : `<form class="stack" id="iform">
        <div class="row"><label>Account <select name="account">${st.accounts.map((a) => `<option value="${a.id}">${esc(a.email)}</option>`).join("")}</select></label>
          <label>iPhone <select name="pairing">${devOptions(devs)}</select></label>
          <input name="udid" placeholder="UDID des iPhones" hidden class="mono" style="width:300px"></div>
        <div class="row"><label>App <select name="kind"><option value="lc-sidestore">LiveContainer + SideStore</option><option value="sidestore">SideStore</option><option value="url">Andere IPA (Link)</option></select></label>
          <label>Version <select name="channel"><option value="nightly" selected>Nightly</option><option value="stable">Stable</option></select></label>
          <input name="url" type="url" placeholder="https://…/App.ipa" hidden style="width:280px"></div>
        <div class="small" data-stable-hint hidden><span class="badge err">Hinweis</span> SideStore Stable (0.6.x) kann keine RPPairing-Datei – ab iOS 26.4 meldet es dann „VPN/WLAN nicht verbunden“ und aktualisiert nicht. Nightly (0.7) nehmen.</div>
        ${viaRadios(devs.length)}
        <div><button class="primary">Installieren</button></div></form>`}
      <div class="muted small">Eigene Apps aus der Bibliothek: auf der App-Seite „Mit Apple-ID installieren“.</div></div>

    <div class="panel"><h2>Installiert</h2>
      ${st.sideloads.length ? `<table><tbody>${st.sideloads.map((x) => { const d = daysLeft(x.expires_at); return `<tr data-sid="${x.id}">
          <td><b>${esc(x.app_name || x.bundle_id)}</b> <span class="badge">${{ usb: "USB", wifi: "WLAN", safari: "Safari" }[x.via] || x.via}</span>
            ${x.ota_url ? `<a class="btn sm" href="${esc(x.ota_url)}" target="_blank">Installationsseite</a>` : ""}
            <div class="muted small">${esc(x.device || x.udid)} · ${esc(x.email)} · ${d == null ? "" : d > 0 ? `läuft noch ${String(d).replace(".", ",")} Tage` : '<span class="badge err">abgelaufen</span>'}</div>
            ${x.last_error ? `<div class="small"><span class="badge err">Fehler</span> ${esc(x.last_error)}</div>` : ""}</td>
          <td class="row" style="justify-content:flex-end">${x.via === "safari" ? "" : `<label class="check small"><input type="checkbox" data-auto ${x.auto_refresh ? "checked" : ""}> automatisch</label>`}
            <button class="sm primary" data-refresh>${x.via === "safari" ? "Neu signieren" : "Jetzt erneuern"}</button><button class="sm danger" data-sdel>Entfernen</button></td></tr>`; }).join("")}</tbody></table>`
        : '<div class="muted small">Noch nichts installiert.</div>'}</div>`;

  $("#aform").onsubmit = guard(async (e) => {
    e.preventDefault();
    const f = new FormData(e.target);
    const { job } = await api("POST", "/appleid", { email: f.get("email"), password: f.get("password") });
    e.target.reset();
    await appleJob(job, "Bei Apple anmelden");
    renderAppleId();
  });
  $$("tr[data-aid]").forEach((tr) => {
    const id = tr.dataset.aid;
    $("[data-relogin]", tr).onclick = guard(async () => { const { job } = await api("POST", `/appleid/${id}`, {}); await appleJob(job, "Bei Apple anmelden"); renderAppleId(); });
    $("[data-certs]", tr).onclick = guard(() => appleCerts(id));
    $("[data-adel]", tr).onclick = guard(async () => { if (!confirm("Account und gespeichertes Passwort entfernen? Installierte Apps laufen bis zum Ablauf weiter.")) return; await api("DELETE", `/appleid/${id}`); renderAppleId(); });
  });
  const iform = $("#iform");
  if (iform) {
    const sync = () => {
      const url = iform.kind.value === "url"; iform.url.hidden = !url; iform.url.required = url; iform.channel.parentElement.hidden = url;
      $("[data-stable-hint]", iform).hidden = url || iform.channel.value !== "stable";
    };
    iform.kind.onchange = sync; iform.channel.onchange = sync; sync();
    bindVia(iform);
    iform.onsubmit = guard(async (e) => {
      e.preventDefault();
      const src = iform.kind.value === "url" ? { kind: "url", url: iform.url.value } : { kind: iform.kind.value, channel: iform.channel.value };
      await startAppleInstall(iform, src);
      renderAppleId();
    });
  }
  $$("tr[data-sid]").forEach((tr) => {
    const id = tr.dataset.sid;
    const auto = $("[data-auto]", tr);
    if (auto) auto.onchange = guard(async (e) => { await api("PATCH", `/sideloads/${id}`, { auto_refresh: e.target.checked }); });
    $("[data-refresh]", tr).onclick = guard(async () => { const { job } = await api("POST", `/sideloads/${id}/refresh`, {}); const j = await appleJob(job, "Erneuern"); showOta(j); renderAppleId(); });
    $("[data-sdel]", tr).onclick = guard(async () => { if (!confirm("Aus der Liste entfernen? (Die App bleibt auf dem iPhone, wird aber nicht mehr erneuert.)")) return; await api("DELETE", `/sideloads/${id}`); renderAppleId(); });
  });
}

// -------------------------------------------------------------- downloads --
const dlStatus = { wartet: "wartet", läuft: "lädt", auswahl: "Auswahl nötig", fertig: "fertig", fehler: "Fehler", abgebrochen: "abgebrochen" };

async function renderDownloads() {
  const [{ downloads }, s] = await Promise.all([api("GET", "/downloads"), api("GET", "/settings")]);
  const endpoint = `${s.base_url_effective}/api/v1/downloads`;
  view.innerHTML = `<div class="head"><div><h1>Downloads</h1><div class="muted">IPA-Links laden – direkt, von Webseiten, Release-Seiten oder itms-services-Links.</div></div></div>
    <form class="panel row" id="dlform"><input name="url" placeholder="https://… (IPA-Link, Webseite oder Repo-URL)" style="flex:1;min-width:260px" required>
      <input name="notes" placeholder="Notiz (optional)" style="width:200px"><button class="primary">Laden</button></form>
    <div class="panel">${downloads.length ? `<table><tbody>${downloads.map((d) => `<tr data-id="${d.id}">
      <td style="max-width:420px"><div class="mono small" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(d.url)}">${esc(d.url)}</div>
        <div class="small muted">${fmtDate(d.created_at)}${d.via === "shortcut" ? " · per Kurzbefehl" : ""}${d.notes ? " · " + esc(d.notes) : ""}</div>
        ${d.status === "läuft" ? `<progress max="${d.total || 1}" value="${d.received}"></progress><div class="small muted">${d.received ? fmtSize(d.received) + (d.total ? " von " + fmtSize(d.total) : "") : "verbinde …"}</div>` : ""}
        ${d.status === "fehler" ? `<div class="small"><span class="badge err">Fehler</span> ${esc(d.error)}</div>` : ""}
        ${d.status === "auswahl" ? `<div class="small" style="margin-top:6px">Mehrere IPAs gefunden – bitte wählen:</div>${d.candidates.map((c, i) => `<div><button class="sm" data-pick="${i}">${esc(c.label)}${c.size ? " · " + fmtSize(c.size) : ""}</button></div>`).join("")}` : ""}
        ${d.status === "fertig" && d.app ? `<div class="small">✓ <a href="#/app/${d.app.id}">${esc(d.app.name)}</a> ${esc(d.build?.version || "")} (${esc(d.build?.build_version || "")})</div>` : ""}
        ${d.repo_hint && !d.repo_watched ? `<div style="margin-top:6px"><button class="sm" data-watch>Repo ${esc(d.repo_hint.repo)} überwachen</button></div>` : ""}</td>
      <td><span class="badge ${d.status === "fertig" ? "release" : d.status === "fehler" ? "err" : ""}">${dlStatus[d.status] || esc(d.status)}</span></td>
      <td class="row" style="justify-content:flex-end">${["fehler", "abgebrochen"].includes(d.status) ? '<button class="sm" data-retry>Erneut</button>' : ""}
        <button class="sm danger" data-del>${["wartet", "läuft"].includes(d.status) ? "Abbrechen" : "Entfernen"}</button></td></tr>`).join("")}</tbody></table>`
      : '<div class="muted">Noch keine Downloads.</div>'}</div>

    <div class="panel stack"><h2>iOS-Kurzbefehl „An ipa-source senden“</h2>
      <div class="muted small">Damit schickst du Links direkt aus Safari (oder jeder App mit Teilen-Menü) an deinen Server. Signierte Kurzbefehl-Dateien kann nur Apple erzeugen – deshalb baust du ihn einmal selbst (2 Minuten), danach kannst du ihn per iCloud-Link teilen.</div>
      <div><label>1. Token für den Kurzbefehl (darf nur hochladen/laden)</label>
        <div id="sctoken"><button class="sm primary" id="mktoken">Token erstellen</button></div></div>
      <div><label>2. Adresse</label>${copyBox(endpoint)}</div>
      <ol class="small" style="line-height:1.7;margin:0;padding-left:20px">
        <li>App <b>Kurzbefehle</b> → <b>+</b> → oben auf den Namen tippen → „An ipa-source senden“.</li>
        <li>Unten auf <b>(i)</b>: <b>Im Share-Sheet anzeigen</b> einschalten. Bei „Share-Sheet-Typen“ nur <b>URLs</b> und <b>Safari-Webseiten</b> lassen.
          „Wenn keine Eingabe“: <b>Zwischenablage abrufen</b> (dann funktioniert er auch per Siri/Home-Bildschirm mit kopiertem Link).</li>
        <li>Aktion <b>Inhalte von URL abrufen</b> hinzufügen. URL = die Adresse oben. Auf „Mehr anzeigen“:
          Methode <b>POST</b> · Header: <code>Authorization</code> = <code>Bearer &lt;Token&gt;</code> ·
          Anfragetext <b>JSON</b> → Feld hinzufügen: Typ <b>Text</b>, Schlüssel <code>url</code>, Wert: Variable <b>Kurzbefehleingabe</b>.</li>
        <li>Aktion <b>Wörterbuchwert abrufen</b>: Schlüssel <code>message</code> aus <b>Inhalte von URL</b>.</li>
        <li>Aktion <b>Mitteilung anzeigen</b> mit dem <b>Wörterbuchwert</b>.</li>
      </ol>
      <div class="muted small">Hinter Pangolin: den Pfad <code>/api/v1/downloads</code> ohne Login freigeben – er ist durch das Token geschützt.</div>
    </div>`;

  $("#dlform").onsubmit = guard(async (e) => {
    e.preventDefault();
    const f = new FormData(e.target);
    await api("POST", "/downloads", { url: f.get("url"), notes: f.get("notes") });
    e.target.reset(); renderDownloads();
  });
  $("#mktoken").onclick = guard(async () => {
    const r = await api("POST", "/tokens", { name: "iOS Kurzbefehl", scope: "upload" });
    $("#sctoken").innerHTML = `${copyBox("Bearer " + r.token)}<div class="muted small">Nur jetzt sichtbar – komplett (inkl. „Bearer “) als Header-Wert eintragen.</div>`;
  });
  $$("tr[data-id]").forEach((tr) => {
    const d = downloads.find((x) => String(x.id) === tr.dataset.id);
    $$("[data-pick]", tr).forEach((b) => b.onclick = guard(async () => { await api("POST", `/downloads/${d.id}/choose`, { url: d.candidates[+b.dataset.pick].url }); renderDownloads(); }));
    $("[data-retry]", tr)?.addEventListener("click", guard(async () => { await api("POST", `/downloads/${d.id}/retry`); renderDownloads(); }));
    $("[data-del]", tr).onclick = guard(async () => { await api("DELETE", `/downloads/${d.id}`); renderDownloads(); });
    $("[data-watch]", tr)?.addEventListener("click", () => bindSourceForm(modal(sourceForm({ kind: d.repo_hint.kind, host: d.repo_hint.host, repo: d.repo_hint.repo, keep_releases: 2 }),
      async (f) => { await api("POST", "/sources", sourcePayload(f)); toast("Repo wird überwacht"); renderDownloads(); })));
  });
  if (downloads.some((d) => ["wartet", "läuft"].includes(d.status))) {
    clearInterval(timer);
    timer = setInterval(() => {
      if (!location.hash.startsWith("#/downloads")) return clearInterval(timer);
      const busy = $("#sctoken input") || document.activeElement?.closest("#dlform") || $("#modal").open;
      if (!busy) renderDownloads();
    }, 2000);
  }
}

// --------------------------------------------------------- icon designer --
const ICON_SIZES = [1024, 180, 167, 152, 120, 76];

async function renderIconDesigner(id) {
  const a = await api("GET", `/apps/${id}`);
  const st = { img: null, zoom: 1, x: 0, y: 0, bg1: "#ffffff", bg2: "#5c7aea", grad: false, angle: 135,
               text: "", tsize: 300, tcolor: "#ffffff", ty: 50, tweight: "700", shadow: false };
  view.innerHTML = `<div class="head"><div><h1>Icon gestalten</h1><div class="muted"><a href="#/app/${a.id}">${esc(a.name)}</a> · ${esc(a.bundle_id)}</div></div></div>
  <div class="designer">
    <div class="panel stack" style="text-align:center">
      <canvas id="cv" width="1024" height="1024" class="icon-canvas"></canvas>
      <div class="muted small">Bild mit der Maus/dem Finger verschieben · Mausrad zoomt</div>
      <div class="row" style="justify-content:center;gap:24px">
        <div class="home light"><canvas width="120" height="120" class="mini"></canvas><span>${esc(a.name)}</span></div>
        <div class="home dark"><canvas width="120" height="120" class="mini"></canvas><span>${esc(a.name)}</span></div>
      </div>
    </div>
    <div class="stack">
      <div class="panel stack"><h2>Bild</h2>
        <div class="row"><label class="btn sm">Datei wählen<input type="file" accept="image/*" id="dfile" hidden></label>
          <button class="sm" id="dcurrent">Aktuelles Icon</button><button class="sm" id="dclear">Kein Bild</button></div>
        <div class="copy"><input id="durl" placeholder="Bild-URL aus dem Internet (PNG, JPG, SVG, WebP)"><button class="sm" id="dload">Laden</button></div>
        <div class="muted small">Tipp: Bild kopieren und hier mit Strg/⌘+V einfügen.</div>
        <div><label>Größe <span id="zv"></span></label><input type="range" id="zoom" min="5" max="400" value="100"></div>
        <div class="row"><button class="sm" id="dcenter">Zentrieren</button><button class="sm" id="dfill">Füllend</button><button class="sm" id="dfit">Einpassen</button></div>
      </div>
      <div class="panel stack"><h2>Hintergrund</h2>
        <div class="row"><input type="color" id="bg1" value="#ffffff"><label class="check"><input type="checkbox" id="grad"> Verlauf</label>
          <input type="color" id="bg2" value="#5c7aea"><input type="range" id="angle" min="0" max="360" value="135" style="flex:1"></div>
        <div class="row">${["#ffffff", "#000000", "#1c1c1e", "#5c7aea", "#ff3b30", "#ff9500", "#34c759", "#007aff", "#af52de"].map((c) => `<button class="swatch" data-c="${c}" style="background:${c}" title="${c}"></button>`).join("")}</div>
      </div>
      <div class="panel stack"><h2>Text / Emoji</h2>
        <input id="dtext" placeholder="z. B. R5 oder 📡" maxlength="12">
        <div class="row"><input type="color" id="tcolor" value="#ffffff"><select id="tweight" style="width:auto"><option value="400">Normal</option><option value="700" selected>Fett</option><option value="900">Schwarz</option></select>
          <label class="check"><input type="checkbox" id="tshadow"> Schatten</label></div>
        <div><label>Textgröße</label><input type="range" id="tsize" min="60" max="800" value="300"></div>
        <div><label>Vertikale Position</label><input type="range" id="ty" min="10" max="90" value="50"></div>
      </div>
      <div class="panel stack"><h2>Speichern</h2>
        <label class="check"><input type="checkbox" id="sinject" checked> In alle vorhandenen Builds einbauen (Homescreen-Icon)</label>
        <label class="check"><input type="checkbox" id="sauto" ${a.auto_inject || !a.icon_custom ? "checked" : ""}> Auch in künftige Builds automatisch einbauen</label>
        <div class="row"><button class="primary" id="dsave">Speichern</button><a class="btn" href="#/app/${a.id}">Abbrechen</a>
          <button class="sm link" id="dpng">Als PNG herunterladen</button></div>
      </div>
    </div>
  </div>`;

  const cv = $("#cv"), ctx = cv.getContext("2d");
  const minis = $$(".mini");

  function base() { // scale at which the image fits ("contain") in 80 % of the canvas
    if (!st.img) return 1;
    return Math.min(1024 * 0.8 / st.img.width, 1024 * 0.8 / st.img.height);
  }
  function paint(c, size) {
    const k = size / 1024;
    c.save();
    c.clearRect(0, 0, size, size);
    if (st.grad) {
      const r = (st.angle - 90) * Math.PI / 180, cx = size / 2, d = size / 2;
      const g = c.createLinearGradient(cx - Math.cos(r) * d, cx - Math.sin(r) * d, cx + Math.cos(r) * d, cx + Math.sin(r) * d);
      g.addColorStop(0, st.bg1); g.addColorStop(1, st.bg2); c.fillStyle = g;
    } else c.fillStyle = st.bg1;
    c.fillRect(0, 0, size, size);
    c.imageSmoothingEnabled = true; c.imageSmoothingQuality = "high";
    if (st.img) {
      const s = base() * st.zoom * k, w = st.img.width * s, h = st.img.height * s;
      c.drawImage(st.img, size / 2 - w / 2 + st.x * k, size / 2 - h / 2 + st.y * k, w, h);
    }
    if (st.text) {
      c.font = `${st.tweight} ${st.tsize * k}px -apple-system, "SF Pro Rounded", "Segoe UI", system-ui, sans-serif`;
      c.textAlign = "center"; c.textBaseline = "middle"; c.fillStyle = st.tcolor;
      if (st.shadow) { c.shadowColor = "rgba(0,0,0,.35)"; c.shadowBlur = 24 * k; c.shadowOffsetY = 8 * k; }
      c.fillText(st.text, size / 2, size * st.ty / 100);
    }
    c.restore();
  }
  function draw() {
    paint(ctx, 1024);
    minis.forEach((m) => paint(m.getContext("2d"), 120));
    $("#zv").textContent = `${Math.round(st.zoom * 100)} %`;
  }
  async function loadSrc(src) {
    const img = new Image();
    img.decoding = "async";
    await new Promise((ok, bad) => { img.onload = ok; img.onerror = () => bad(new Error("Bild konnte nicht geöffnet werden")); img.src = src; });
    if (!img.width) { img.width = 1024; img.height = 1024; }  // SVG without intrinsic size
    st.img = img; st.zoom = 1; st.x = 0; st.y = 0; $("#zoom").value = 100;
    draw();
  }
  const loadBlob = (blob) => loadSrc(URL.createObjectURL(blob));

  $("#dfile").onchange = guard(async (e) => { if (e.target.files[0]) await loadBlob(e.target.files[0]); });
  $("#dload").onclick = guard(async () => {
    const url = $("#durl").value.trim(); if (!url) return;
    const res = await fetch(`/api/v1/tools/fetch-image?url=${encodeURIComponent(url)}`, { credentials: "same-origin" });
    if (!res.ok) throw new Error((await res.json().catch(() => ({})))?.error?.message || `HTTP ${res.status}`);
    await loadBlob(await res.blob());
  });
  $("#dcurrent").onclick = guard(async () => {
    if (!a.icon) throw new Error("Die App hat noch kein Icon");
    const same = a.icon.startsWith(location.origin) || a.icon.startsWith("/");
    const res = await fetch(same ? a.icon : `/api/v1/tools/fetch-image?url=${encodeURIComponent(a.icon)}`, { credentials: "same-origin" });
    await loadBlob(await res.blob());
  });
  $("#dclear").onclick = () => { st.img = null; draw(); };
  const onPaste = guard(async (e) => {
    if (!location.hash.startsWith("#/icon/")) return document.removeEventListener("paste", onPaste);
    const item = [...(e.clipboardData?.items || [])].find((i) => i.type.startsWith("image/"));
    if (item) { e.preventDefault(); await loadBlob(item.getAsFile()); return; }
    const txt = e.clipboardData?.getData("text") || "";
    if (/^https?:\/\//.test(txt) && document.activeElement !== $("#durl")) { $("#durl").value = txt; $("#dload").click(); }
  });
  document.addEventListener("paste", onPaste);

  $("#zoom").oninput = (e) => { st.zoom = e.target.value / 100; draw(); };
  $("#dcenter").onclick = () => { st.x = 0; st.y = 0; draw(); };
  $("#dfit").onclick = () => { st.zoom = 1; st.x = 0; st.y = 0; $("#zoom").value = 100; draw(); };
  $("#dfill").onclick = () => {
    if (!st.img) return;
    st.zoom = Math.max(1024 / st.img.width, 1024 / st.img.height) / base(); st.x = 0; st.y = 0;
    $("#zoom").value = Math.min(400, st.zoom * 100); draw();
  };
  // drag + wheel
  let drag = null;
  cv.onpointerdown = (e) => { drag = { x: e.clientX, y: e.clientY, sx: st.x, sy: st.y }; cv.setPointerCapture(e.pointerId); };
  cv.onpointermove = (e) => {
    if (!drag) return;
    const k = 1024 / cv.getBoundingClientRect().width;
    st.x = drag.sx + (e.clientX - drag.x) * k; st.y = drag.sy + (e.clientY - drag.y) * k; draw();
  };
  cv.onpointerup = cv.onpointercancel = () => { drag = null; };
  cv.onwheel = (e) => {
    e.preventDefault();
    st.zoom = Math.min(4, Math.max(0.05, st.zoom * (e.deltaY < 0 ? 1.06 : 1 / 1.06)));
    $("#zoom").value = st.zoom * 100; draw();
  };
  // background + text
  const bind = (sel, key, conv = (v) => v, ev = "input") => { $(sel).addEventListener(ev, (e) => { st[key] = conv(e.target.type === "checkbox" ? e.target.checked : e.target.value); draw(); }); };
  bind("#bg1", "bg1"); bind("#bg2", "bg2"); bind("#grad", "grad", Boolean, "change"); bind("#angle", "angle", Number);
  bind("#dtext", "text"); bind("#tcolor", "tcolor"); bind("#tweight", "tweight", String, "change");
  bind("#tshadow", "shadow", Boolean, "change"); bind("#tsize", "tsize", Number); bind("#ty", "ty", Number);
  $$(".swatch").forEach((b) => b.onclick = () => { st.bg1 = b.dataset.c; $("#bg1").value = b.dataset.c; draw(); });

  const render = (px) => new Promise((ok) => {
    const c = document.createElement("canvas"); c.width = c.height = px;
    paint(c.getContext("2d"), px); c.toBlob(ok, "image/png");
  });
  $("#dpng").onclick = guard(async () => {
    const blob = await render(1024);
    const l = document.createElement("a"); l.href = URL.createObjectURL(blob); l.download = `${a.name}-icon.png`; l.click();
  });
  $("#dsave").onclick = guard(async () => {
    if (!st.img && !st.text && !st.grad && st.bg1.toLowerCase() === "#ffffff") throw new Error("Das Icon ist noch leer");
    $("#dsave").disabled = true;
    try {
      const fd = new FormData();
      for (const px of ICON_SIZES) fd.append(`icon_${px}`, await render(px), `${px}.png`);
      fd.append("inject", $("#sinject").checked ? "all" : "none");
      fd.append("auto_inject", $("#sauto").checked ? "1" : "0");
      await api("PUT", `/apps/${a.id}/custom-icon`, fd);
      toast($("#sinject").checked ? "Gespeichert – Icon wird in die Builds eingebaut" : "Gespeichert");
      location.hash = `#/app/${a.id}`;
    } finally { $("#dsave").disabled = false; }
  });
  draw();
}

// --------------------------------------------------------------- upload --
function renderUpload() {
  view.innerHTML = `<div class="head"><div><h1>Upload</h1><div class="muted">IPAs direkt hochladen – Bundle-ID, Version und Icon werden automatisch gelesen.</div></div></div>
    <div class="panel"><label class="drop" id="drop"><input type="file" accept=".ipa" multiple hidden id="files">
      <div style="font-size:1.1rem;font-weight:600">IPA hierher ziehen oder klicken</div><div class="muted small">mehrere Dateien möglich · große Dateien werden in Teilen übertragen und lassen sich nach Abbruch fortsetzen (Datei einfach erneut wählen)</div></label>
      <div style="margin-top:14px"><label>Release-Notizen (optional, für alle Dateien)</label><input id="notes"></div></div>
    <div id="results" class="stack"></div>`;
  const drop = $("#drop");
  const handle = (files) => [...files].forEach(uploadOne);
  $("#files").onchange = (e) => handle(e.target.files);
  drop.ondragover = (e) => { e.preventDefault(); drop.classList.add("over"); };
  drop.ondragleave = () => drop.classList.remove("over");
  drop.ondrop = (e) => { e.preventDefault(); drop.classList.remove("over"); handle(e.dataTransfer.files); };
}

// Chunked, resumable upload: survives proxy limits, flaky Wi-Fi and page reloads
const sessKey = (f) => `ipas-upload:${f.name}:${f.size}:${f.lastModified}`;
const lsGet = (k) => { try { return localStorage.getItem(k); } catch { return null; } };
const lsSet = (k, v) => { try { v == null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch { /* */ } };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function uploadOne(file) {
  const row = document.createElement("div");
  row.className = "panel";
  row.innerHTML = `<div class="row spread"><b>${esc(file.name)}</b><span class="muted small">${fmtSize(file.size)}</span></div>
    <progress max="100" value="0"></progress>
    <div class="row spread"><div class="small muted" data-s>startet …</div><div class="row">
      <button class="sm" data-resume hidden>Fortsetzen</button><button class="sm danger" data-cancel>Abbrechen</button></div></div>`;
  $("#results").prepend(row);
  const status = (h) => { $("[data-s]", row).innerHTML = h; };
  const bar = $("progress", row);
  let cancelled = false, sid = null;

  $("[data-cancel]", row).onclick = async () => {
    cancelled = true;
    if (sid) { await api("DELETE", `/uploads/sessions/${sid}`).catch(() => {}); lsSet(sessKey(file), null); }
    status("abgebrochen"); $("[data-cancel]", row).hidden = true; $("[data-resume]", row).hidden = true;
  };
  $("[data-resume]", row).onclick = () => { $("[data-resume]", row).hidden = true; run(); };

  async function run() {
    try {
      // 1) find or create the session
      let sess = null;
      sid = lsGet(sessKey(file));
      if (sid) sess = await api("GET", `/uploads/sessions/${sid}`).catch(() => null);
      if (!sess || sess.status === "error") {
        sess = await api("POST", "/uploads/sessions", { filename: file.name, size: file.size, notes: $("#notes").value });
        sid = sess.id; lsSet(sessKey(file), sid);
      } else if (sess.received) {
        status(`setze bei ${fmtSize(sess.received)} fort …`);
      }
      // 2) send chunks
      let offset = sess.received || 0;
      const chunk = sess.chunk_size || 32 * 1024 * 1024;
      const t0 = Date.now(), start = offset;
      while (offset < file.size && sess.status === "uploading") {
        if (cancelled) return;
        const blob = file.slice(offset, Math.min(offset + chunk, file.size));
        let tries = 0;
        for (;;) {
          const res = await fetch(`/api/v1/uploads/sessions/${sid}?offset=${offset}`, {
            method: "PUT", headers: { "X-Requested-With": "ipa-source" }, body: blob, credentials: "same-origin",
          }).catch(() => null);
          if (res && res.ok) { offset = (await res.json()).received; break; }
          if (res && res.status === 409) { offset = (await res.json()).received; break; }   // server knows better
          if (res && res.status < 500 && res.status !== 408 && res.status !== 429) {
            const d = await res.json().catch(() => ({}));
            throw new Error(d?.error?.message || `HTTP ${res.status}`);
          }
          if (++tries > 6) throw new Error("Verbindung mehrfach abgebrochen");
          status(`Verbindungsfehler – neuer Versuch ${tries}/6 …`);
          await sleep(Math.min(30000, 1000 * 2 ** tries));
        }
        bar.value = (offset / file.size) * 100;
        const rate = (offset - start) / Math.max(1, (Date.now() - t0) / 1000);
        const eta = rate > 0 ? Math.round((file.size - offset) / rate) : 0;
        status(`${fmtSize(offset)} von ${fmtSize(file.size)} · ${fmtSize(rate)}/s · noch ca. ${eta > 90 ? Math.round(eta / 60) + " min" : eta + " s"}`);
      }
      // 3) finish + wait for import
      status("wird verarbeitet (Prüfsumme, Metadaten) …");
      sess = await api("POST", `/uploads/sessions/${sid}/complete`);
      while (sess.status === "processing") { await sleep(2000); sess = await api("GET", `/uploads/sessions/${sid}`); }
      lsSet(sessKey(file), null);
      $("[data-cancel]", row).hidden = true;
      if (sess.status === "done") {
        bar.value = 100;
        status(`✓ <a href="#/app/${sess.app.id}">${esc(sess.app.name)}</a> ${esc(sess.build.version)} (${esc(sess.build.build_version)}) importiert`);
      } else {
        status(`<span class="badge err">Fehler</span> ${esc(sess.error)}`);
      }
    } catch (e) {
      if (cancelled) return;
      status(`<span class="badge err">Unterbrochen</span> ${esc(e.message)}`);
      $("[data-resume]", row).hidden = false;
    }
  }
  run();
}

// ----------------------------------------------------------------- feed --
async function renderFeed() {
  const [u, s, { tokens }] = await Promise.all([api("GET", "/feed"), api("GET", "/settings"), api("GET", "/tokens")]);
  view.innerHTML = `<div class="head"><div><h1>Feed &amp; Zugänge</h1></div></div>
    <div class="panel stack"><h2>Source-URLs</h2>
      <div><label>AltStore / SideStore / Feather</label>${copyBox(u.apps_json)}</div>
      <div><label>KravaSign / ESign (Legacy-Format)</label>${copyBox(u.legacy_json)}</div>
      <div><label>Apple-TV-Apps (tvOS, eigener Feed)</label>${copyBox(u.tvos_json)}</div>
      <div class="row spread"><label class="check"><input type="checkbox" id="priv" ${u.private ? "checked" : ""}> Privater Feed (URL enthält geheimen Schlüssel)</label>
        <button class="sm" id="rotate" ${u.private ? "" : "disabled"}>Schlüssel neu erzeugen</button></div></div>

    <div class="panel stack"><h2>WebDAV</h2>
      <div class="muted small">IPAs in den Hauptordner legen → werden automatisch importiert. Jede App erscheint als Ordner mit ihren Builds. Anmeldung mit Benutzer + Passwort oder Benutzer + API-Token.</div>
      ${copyBox(u.webdav_url)}</div>

    <div class="panel stack"><h2>GitHub-Webhook (optional)</h2>
      <div class="muted small">Im App-Repo unter Settings → Webhooks eintragen (Content type <code>application/json</code>, Events: <i>Releases</i> und <i>Workflow runs</i>). Dann wird sofort nach einem Build synchronisiert – der Server muss dafür aus dem Internet erreichbar sein.</div>
      <div><label>Payload URL</label>${copyBox(u.webhook_url)}</div><div><label>Secret</label>${copyBox(s.webhook_secret)}</div></div>

    <div class="panel"><div class="row spread"><h2>API-Tokens</h2><button class="primary sm" id="newtok">Token erstellen</button></div>
      <div class="muted small" style="margin-bottom:10px">Für CI-Uploads (<code>upload</code>), Lesezugriff (<code>read</code>) oder die iOS-App (<code>full</code>).</div>
      ${tokens.length ? `<table><thead><tr><th>Name</th><th>Scope</th><th>Präfix</th><th>Zuletzt benutzt</th><th></th></tr></thead><tbody>${tokens.map((t) => `<tr>
        <td>${esc(t.name)}</td><td><span class="badge">${esc(t.scope)}</span></td><td class="mono small">${esc(t.prefix)}…</td>
        <td class="small">${fmtDate(t.last_used_at)}</td><td style="text-align:right"><button class="sm danger" data-del="${t.id}">Widerrufen</button></td></tr>`).join("")}</tbody></table>` : '<div class="muted">Keine Tokens.</div>'}</div>

    <div class="panel stack"><h2>Upload aus GitHub Actions</h2>
      <div class="muted small">Alternative zum Abholen: Der Workflow schiebt die IPA direkt hierher (Secrets <code>IPA_SOURCE_URL</code> und <code>IPA_SOURCE_TOKEN</code> mit Scope <i>upload</i>).</div>
      <pre class="mono small panel" style="overflow:auto;margin:0">- name: Upload to ipa-source
  run: |
    curl -fsS -X PUT -H "Authorization: Bearer \${{ secrets.IPA_SOURCE_TOKEN }}" \\
      --data-binary @build/MyApp.ipa \\
      "\${{ secrets.IPA_SOURCE_URL }}/api/v1/uploads?filename=MyApp.ipa&amp;notes=\${{ github.sha }}"</pre></div>`;

  $("#priv").onchange = guard(async (e) => { await api("PATCH", "/settings", { feed_private: e.target.checked }); renderFeed(); });
  $("#rotate").onclick = guard(async () => { if (!confirm("Alte Feed-URLs funktionieren danach nicht mehr. Fortfahren?")) return; await api("POST", "/feed/rotate-key"); renderFeed(); });
  $("#newtok").onclick = () => modal(`<h2>API-Token erstellen</h2><div class="form">
      <div><label>Name</label><input name="name" required placeholder="z. B. GitHub Actions"></div>
      <div><label>Scope</label><select name="scope"><option value="upload">upload – nur hochladen</option><option value="read">read – nur lesen</option><option value="full">full – alles</option></select></div></div>
      <div class="row" style="margin-top:16px"><button class="primary">Erstellen</button><button value="cancel">Abbrechen</button></div>`,
    async (f, form) => {
      const r = await api("POST", "/tokens", { name: f.get("name"), scope: f.get("scope") });
      form.innerHTML = `<h2>Token erstellt</h2><p class="muted">Wird nur jetzt angezeigt:</p>${copyBox(r.token)}<div class="row" style="margin-top:16px"><button value="cancel">Fertig</button></div>`;
      form.onsubmit = null; $("#modal").addEventListener("close", renderFeed, { once: true });
      return false;
    });
  $$("[data-del]").forEach((b) => b.onclick = guard(async () => { if (!confirm("Token widerrufen?")) return; await api("DELETE", `/tokens/${b.dataset.del}`); renderFeed(); }));
}

// ------------------------------------------------------------- settings --
async function renderSettings() {
  const [s, gh] = await Promise.all([api("GET", "/settings"), api("GET", "/github")]);
  const field = (k, label, extra = "") => `<div><label>${label}</label><input name="${k}" value="${esc(s[k])}" ${extra}></div>`;
  view.innerHTML = `<div class="head"><h1>Einstellungen</h1></div>
    <div class="panel stack"><h2>GitHub-Verbindung</h2>
      <div>${gh.connected ? `✓ Verbunden als <b>${esc(gh.user || "?")}</b>${gh.from_env ? ' <span class="badge">aus ENV</span>' : ""}` : gh.error ? `<span class="badge err">${esc(gh.error)}</span>` : "Nicht verbunden"}</div>
      <div class="form">
        <div class="full"><label>Personal Access Token (fine-grained: Contents + Actions read-only; classic: <code>repo</code>)</label>
          <div class="copy"><input id="pat" type="password" placeholder="github_pat_…"><button id="savepat">Speichern</button></div></div>
        <div class="full"><label>Oder per GitHub-Login (OAuth-App mit aktiviertem Device Flow – Client-ID eintragen)</label>
          <div class="copy"><input id="clientid" value="${esc(s.github_client_id)}" placeholder="Ov23li…"><button id="device">Mit GitHub anmelden</button></div></div>
      </div>
      ${gh.connected && !gh.from_env ? '<div><button class="danger sm" id="disconnect">Verbindung trennen</button></div>' : ""}</div>

    <form class="panel" id="feedform"><h2>Feed</h2><div class="form">
      ${field("feed_name", "Name")}${field("feed_identifier", "Identifier")}
      ${field("feed_subtitle", "Untertitel")}${field("developer", "Standard-Entwicklername")}
      ${field("feed_tint", "Farbe")}${field("feed_website", "Website")}
      ${field("feed_icon_url", "Icon-URL")}${field("feed_header_url", "Header-URL (3:2)")}
      <div class="full"><label>Beschreibung</label><textarea name="feed_description">${esc(s.feed_description)}</textarea></div>
    </div><h2 style="margin-top:20px">Server</h2><div class="form">
      ${field("base_url", "Öffentliche Basis-URL", `placeholder="${esc(s.base_url_effective)}"`)}
      ${field("sync_interval", "Sync-Intervall (Sekunden)", 'type="number" min="60"')}
      <div class="full"><button class="primary">Speichern</button></div></div></form>

    <form class="panel" id="pwform"><h2>Passwort ändern</h2><div class="form">
      <div><label>Aktuelles Passwort</label><input type="password" name="current" required autocomplete="current-password"></div>
      <div><label>Neues Passwort</label><input type="password" name="new" minlength="8" required autocomplete="new-password"></div>
      <div class="full"><button>Ändern</button></div></div></form>`;

  $("#savepat").onclick = guard(async () => {
    const r = await api("PUT", "/github/token", { token: $("#pat").value.trim() });
    toast(`Verbunden als ${r.user}`); renderSettings();
  });
  $("#disconnect")?.addEventListener("click", guard(async () => { await api("DELETE", "/github/token"); renderSettings(); }));
  $("#device").onclick = guard(async () => {
    await api("PATCH", "/settings", { github_client_id: $("#clientid").value.trim() });
    const d = await api("POST", "/github/device/start");
    let stop = false;
    modal(`<h2>Mit GitHub verbinden</h2><p>Öffne <a href="${esc(d.verification_uri)}" target="_blank" rel="noopener">${esc(d.verification_uri)}</a> und gib diesen Code ein:</p>
      <div class="code-big" data-copy="${esc(d.user_code)}">${esc(d.user_code)}</div><p class="muted small" id="devstate">Warte auf Bestätigung …</p>
      <div class="row"><button value="cancel">Abbrechen</button></div>`);
    $("#modal").addEventListener("close", () => { stop = true; }, { once: true });
    let interval = (d.interval || 5) * 1000;
    while (!stop) {
      await new Promise((r) => setTimeout(r, interval));
      if (stop) break;
      const p = await api("POST", "/github/device/poll", { handle: d.handle });
      if (p.status === "connected") { $("#modal").close(); toast(`Verbunden als ${p.user}`); renderSettings(); break; }
      if (p.status === "slow_down") interval += 5000;
      else if (p.status !== "authorization_pending") { $("#devstate").textContent = `Abgebrochen: ${p.status}`; break; }
    }
  });
  $("#feedform").onsubmit = guard(async (e) => {
    e.preventDefault();
    await api("PATCH", "/settings", Object.fromEntries(new FormData(e.target)));
    toast("Gespeichert");
  });
  $("#pwform").onsubmit = guard(async (e) => {
    e.preventDefault();
    await api("PUT", "/me/password", Object.fromEntries(new FormData(e.target)));
    e.target.reset(); toast("Passwort geändert");
  });
}

// ------------------------------------------------------------------ log --
async function renderLog() {
  const draw = async () => {
    const { events } = await api("GET", "/events?limit=200");
    view.innerHTML = `<div class="head"><h1>Protokoll</h1></div><div class="panel"><table><tbody>${events.map((e) => `<tr>
      <td class="small muted" style="white-space:nowrap">${fmtDate(e.ts)}</td>
      <td>${e.level === "error" ? '<span class="badge err">Fehler</span>' : '<span class="badge">Info</span>'}</td>
      <td class="small">${esc(e.message)}</td></tr>`).join("")}</tbody></table></div>`;
  };
  await draw();
  timer = setInterval(guard(draw), 5000);
}

boot();
