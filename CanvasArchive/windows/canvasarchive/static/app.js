const CSRF = document.querySelector('meta[name="csrf"]').content;
const $ = id => document.getElementById(id);
const api = async (path, body) => {
  const r = await fetch(path, body === undefined ? {} : {method: "POST",
    headers: {"Content-Type": "application/json", "X-CSRF": CSRF}, body: JSON.stringify(body)});
  return r.json();
};
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
let busy = false;
async function refresh() {
  const s = await api("/api/state");
  $("where").textContent = s.archive_dir + (s.base_url ? "  ·  " + s.base_url : "");
  $("connect").hidden = s.connected; $("main").hidden = !s.connected;
  $("sYoutube").checked = s.settings.download_youtube;
  $("sStudio").checked = s.settings.studio === "downloadWhenPermitted";
  if (document.activeElement !== $("sHeight")) $("sHeight").value = s.settings.max_video_height;
  $("courses").innerHTML = s.courses.map(c => `<div class="card">
    <h2><a href="/archive/${encodeURI(c.directory)}/course.html" target="_blank">${esc(c.name)}</a></h2>
    <p class="code">${esc(c.code)}</p>
    <p class="muted small">${c.last_synced_at ? "synced " + esc(c.last_synced_at) : "not synced"}</p>
    <button data-sync="${c.canvas_id}">Sync this course</button></div>`).join("")
    || '<p class="muted">No courses yet — press “Sync all courses”.</p>';
  document.querySelectorAll("[data-sync]").forEach(b => b.onclick = () => start([+b.dataset.sync]));
  render(s.job);
}
function render(job) {
  busy = job.running;
  $("syncAll").disabled = busy; $("cancel").disabled = !busy;
  document.querySelectorAll("[data-sync]").forEach(b => b.disabled = busy);
  $("prog").hidden = !busy && !job.message;
  $("prog").max = Math.max(1, job.total); $("prog").value = job.done;
  $("status").textContent = job.message || "";
  $("log").hidden = !job.log.length; $("log").textContent = job.log.join("\n");
}
async function start(ids) {
  const r = await api("/api/sync", {course_ids: ids});
  if (r.error) $("status").textContent = r.error;
  poll();
}
async function poll() {
  for (;;) {
    const s = await api("/api/job"); render(s);
    if (!s.running) { refresh(); return; }
    await new Promise(r => setTimeout(r, 800));
  }
}
$("syncAll").onclick = () => start(null);
$("choose").onclick = async () => {
  const box = $("chooser");
  if (!box.hidden) { box.hidden = true; return; }
  $("courseList").innerHTML = '<li class="muted">Asking Canvas…</li>'; box.hidden = false;
  const r = await api("/api/courses");
  if (r.error) { $("courseList").innerHTML = '<li class="muted">' + esc(r.error) + "</li>"; return; }
  $("courseList").innerHTML = r.courses.map(c => `<li><label><input type="checkbox" data-cid="${c.id}"
    ${c.included ? "checked" : ""}> ${esc(c.name)} <span class="muted small">${esc(c.term || "")}</span></label></li>`).join("");
};
$("saveCourses").onclick = async () => {
  const off = [...document.querySelectorAll("[data-cid]")].filter(b => !b.checked).map(b => +b.dataset.cid);
  await api("/api/settings", {excluded_courses: off});
  $("courseMsg").textContent = "Saved."; };
$("cancel").onclick = () => api("/api/cancel", {});
$("export").onclick = async () => { $("status").textContent = "Rebuilding site…";
  const r = await api("/api/export", {}); $("status").textContent = r.message || r.error; };
$("forget").onclick = async () => { await api("/api/logout", {}); refresh(); };
$("save").onclick = async () => {
  const r = await api("/api/login", {url: $("url").value, token: $("token").value});
  $("token").value = ""; $("saveMsg").textContent = r.error || "Saved."; refresh(); };
$("saveSettings").onclick = async () => {
  await api("/api/settings", {download_youtube: $("sYoutube").checked,
    studio: $("sStudio").checked ? "downloadWhenPermitted" : "embedOnly",
    max_video_height: parseInt($("sHeight").value) || 720}); refresh(); };
let t;
$("q").oninput = () => { clearTimeout(t); t = setTimeout(async () => {
  const q = $("q").value.trim(); if (!q) { $("hits").innerHTML = ""; return; }
  const r = await api("/api/search?q=" + encodeURIComponent(q));
  $("hits").innerHTML = r.hits.map(h => `<li class="hit"><a href="/archive/${encodeURI(h.path).replace(/#/g, '%23').replace(/\?/g, '%3F')}" target="_blank">${esc(h.title)}</a>
    <span class="chip">${esc(h.kind)}</span><span class="row-sub muted">${h.snippet}</span></li>`).join("")
    || '<li class="muted">No results.</li>'; }, 250); };
refresh().then(() => { if (busy) poll(); });
