const CSRF = document.querySelector('meta[name="csrf"]').content;
const $ = id => document.getElementById(id);
const api = async (path, body) => {
  const r = await fetch(path, body === undefined ? {} : {method: "POST",
    headers: {"Content-Type": "application/json", "X-CSRF": CSRF}, body: JSON.stringify(body)});
  return r.json();
};
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
let busy = false;
let wizard = null;          // null, or {step, reauth}: the setup steps are showing
let state = null;
async function refresh() {
  const s = state = await api("/api/state");
  const until = s.settings.long_sign_in_expires ? "  ·  signed in until " + s.settings.long_sign_in_expires.slice(0, 10) : "";
  $("where").textContent = s.archive_dir + (s.base_url ? "  ·  " + s.base_url : "") + until;
  if (!wizard && (!s.setup_done || !s.connected))
    showStep(s.setup_done ? 2 : 1, s.setup_done);
  $("setup").hidden = !wizard; $("main").hidden = !!wizard; $("where").hidden = !!wizard;
  $("signedOut").hidden = !s.signed_out;
  $("quit").hidden = !s.can_quit;
  $("sYoutube").checked = s.settings.download_youtube;
  $("sStudio").checked = s.settings.studio === "downloadWhenPermitted";
  $("sAudio").checked = s.settings.lecture_audio;
  $("sMarkdown").checked = s.settings.markdown_copies;
  $("sOfficePdf").checked = s.settings.office_pdf_copies;
  $("sTranscribe").checked = s.settings.transcribe_lectures;
  $("sWhisper").value = s.settings.whisper_path || ""; $("sWhisperModel").value = s.settings.whisper_model || "";
  $("sWhisperLang").value = s.settings.whisper_language || "en";
  const names = Object.keys(s.settings.sync_setups || {}).sort((a, b) => a.localeCompare(b));
  $("setupList").innerHTML = names.map(n => `<option>${esc(n)}</option>`).join("") || "<option value=''>None saved yet</option>";
  $("useSetup").disabled = $("deleteSetup").disabled = !names.length;
  $("sDaily").checked = !!s.settings.daily_sync_at;
  if (s.settings.daily_sync_at) $("sDailyAt").value = s.settings.daily_sync_at;
  if (document.activeElement !== $("sMaxMB")) $("sMaxMB").value = s.settings.max_file_mb;
  if (document.activeElement !== $("sHeight")) $("sHeight").value = s.settings.max_video_height;
  $("courses").innerHTML = s.courses.map(c => `<div class="card">
    <h2><a href="/archive/${encodeURI(c.directory)}/course.html" target="_blank" data-viewed="${c.canvas_id}">${esc(c.name)}</a>
      ${c.new_count ? `<span class="chip progress" title="New or changed since you last opened this course">${c.new_count} new</span>` : ""}</h2>
    <p class="code">${esc(c.code)}</p>
    <p class="muted small">${c.last_synced_at ? "synced " + esc(c.last_synced_at) : "not synced"}</p>
    <button data-sync="${c.canvas_id}">Sync this course</button>
    <a class="btn" href="/api/course-zip?dir=${encodeURIComponent(c.directory)}" download>Save as zip</a>
    <button data-arrange="${c.canvas_id}" data-name="${esc(c.name)}">Arrange modules</button></div>`).join("")
    || '<p class="muted">No courses yet — press “Sync all courses”.</p>';
  document.querySelectorAll("[data-sync]").forEach(b => b.onclick = () => start([+b.dataset.sync]));
  document.querySelectorAll("[data-arrange]").forEach(b => b.onclick = () => openArranger(+b.dataset.arrange, b.dataset.name));
  document.querySelectorAll("[data-viewed]").forEach(a => a.addEventListener("click", async () => {
    await api("/api/viewed", {course_id: +a.dataset.viewed}); refresh(); }));
  render(s.job);
}
function render(job) {
  busy = job.running;
  $("syncAll").disabled = busy; $("cancel").disabled = !busy; $("pause").disabled = !busy || !!job.review;
  const paused = (state && state.settings.paused_courses) || [];
  $("resume").hidden = busy || !paused.length;
  $("resume").textContent = `Resume ${paused.length} course${paused.length === 1 ? "" : "s"}`;
  document.querySelectorAll("[data-sync]").forEach(b => b.disabled = busy);
  $("prog").hidden = !busy && !job.message;
  $("prog").max = Math.max(1, job.total); $("prog").value = job.done;
  $("status").textContent = (job.message || "") + (job.left ? " · " + job.left : "");
  const rv = job.review;
  $("review").hidden = !rv;
  if (rv) {
    const mb = b => b ? (b / 1e6).toFixed(b < 1e7 ? 1 : 0) + " MB" : "—";
    $("reviewSummary").textContent = `${rv.new} new, ${rv.updated} updated, about ${mb(rv.bytes)} to download.`;
    $("reviewRows").innerHTML = rv.courses.map(c => `<tr><td>${esc(c.name)}</td><td>${c.new}</td><td>${c.updated}</td>
      <td>${c.gone}</td><td>${mb(c.bytes)}</td></tr>`).join("");
  }
  $("log").hidden = !job.log.length; $("log").textContent = job.log.join("\n");
}
async function start(ids) {
  const r = await api("/api/sync", {course_ids: ids, review: true});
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
$("confirmSync").onclick = async () => { await api("/api/confirm", {}); poll(); };
$("cancelReview").onclick = async () => { await api("/api/cancel", {}); poll(); };
$("choose").onclick = async () => {
  const box = $("chooser");
  if (!box.hidden) { box.hidden = true; return; }
  $("courseList").innerHTML = '<li class="muted">Asking Canvas…</li>'; box.hidden = false;
  const r = await api("/api/courses");
  if (r.error) { $("courseList").innerHTML = '<li class="muted">' + esc(r.error) + "</li>"; return; }
  const groups = (state && state.settings.course_groups) || {};
  $("courseList").innerHTML = r.courses.map(c => `<li><label><input type="checkbox" data-cid="${c.id}"
    ${c.included ? "checked" : ""}> ${esc(c.name)} <span class="muted small">${esc(c.term || "")}</span></label>
    <input type="text" data-group="${c.id}" value="${esc(groups[c.id] || "")}" placeholder="Group (optional), e.g. Finance"
      aria-label="Group for ${esc(c.name)}"></li>`).join("");
};
$("saveCourses").onclick = async () => {
  const off = [...document.querySelectorAll("[data-cid]")].filter(b => !b.checked).map(b => +b.dataset.cid);
  const groups = {};
  document.querySelectorAll("[data-group]").forEach(i => { if (i.value.trim()) groups[i.dataset.group] = i.value.trim(); });
  await api("/api/settings", {excluded_courses: off, course_groups: groups});
  $("courseMsg").textContent = "Saved. Your groups show on the archive's home page after the next sync or Rebuild site."; };
$("cancel").onclick = () => api("/api/cancel", {});
$("pause").onclick = () => api("/api/pause", {});
let arranging = null;   // {course, modules: [{key, title, name}]}
function drawModules() {
  $("moduleRows").innerHTML = arranging.modules.map((m, i) => `<li>
    <button data-up="${i}" aria-label="Move ${esc(m.title)} up" ${i ? "" : "disabled"}>↑</button>
    <button data-down="${i}" aria-label="Move ${esc(m.title)} down" ${i < arranging.modules.length - 1 ? "" : "disabled"}>↓</button>
    <input data-rename="${i}" value="${esc(m.name)}" placeholder="${esc(m.title)}" aria-label="Name for ${esc(m.title)}"></li>`).join("")
    || '<li class="muted">No modules saved for this course yet.</li>';
  const swap = (a, b) => { const l = arranging.modules; [l[a], l[b]] = [l[b], l[a]]; drawModules(); };
  document.querySelectorAll("[data-up]").forEach(b => b.onclick = () => swap(+b.dataset.up, +b.dataset.up - 1));
  document.querySelectorAll("[data-down]").forEach(b => b.onclick = () => swap(+b.dataset.down, +b.dataset.down + 1));
  document.querySelectorAll("[data-rename]").forEach(f => f.oninput = () => { arranging.modules[+f.dataset.rename].name = f.value; });
}
async function openArranger(course, name) {
  const r = await api("/api/modules?course=" + course);
  arranging = {course, modules: r.modules};
  $("arrangeTitle").textContent = "Arrange modules: " + name; $("arrangeMsg").textContent = "";
  $("arranger").hidden = false; drawModules(); $("arranger").scrollIntoView();
}
$("saveModules").onclick = async () => {
  const names = Object.fromEntries(arranging.modules.filter(m => m.name.trim()).map(m => [m.key, m.name]));
  const r = await api("/api/modules", {course_id: arranging.course, order: arranging.modules.map(m => m.key), names});
  $("arrangeMsg").textContent = r.error || "Saved. The course page now uses this order."; };
$("canvasOrder").onclick = async () => {
  const r = await api("/api/modules", {course_id: arranging.course, order: [], names: {}});
  $("arrangeMsg").textContent = r.error || "Back to Canvas's order and names.";
  openArranger(arranging.course, $("arrangeTitle").textContent.replace("Arrange modules: ", "")); };
$("closeArranger").onclick = () => { $("arranger").hidden = true; };
const setupAction = async (action, name) => {
  const r = await api("/api/setups", {action, name});
  $("updateMsg").textContent = r.error || (action === "use" ? `Using "${name}".` : "Saved setups updated.");
  refresh(); };
$("useSetup").onclick = () => setupAction("use", $("setupList").value);
$("deleteSetup").onclick = () => setupAction("delete", $("setupList").value);
$("saveSetup").onclick = () => { const n = prompt("Name this setup (e.g. This term, no videos)"); if (n) setupAction("save", n); };
$("resume").onclick = async () => {
  const r = await api("/api/resume", {});
  if (r.error) $("status").textContent = r.error; else poll(); };
$("export").onclick = async () => { $("status").textContent = "Rebuilding site…";
  const r = await api("/api/export", {}); $("status").textContent = r.message || r.error; };
$("forget").onclick = async () => { await api("/api/logout", {}); refresh(); };
$("quit").onclick = async () => { await api("/api/quit", {});
  document.body.innerHTML = '<main class="content"><h1>CanvasArchive has closed.</h1><p>You can close this tab.</p></main>'; };

// ------------------------------------------------------------ guided setup
const STEP_NAMES = ["Your Canvas", "Sign in", "Where to save", "Your courses"];
function showStep(step, reauth = wizard?.reauth ?? false) {
  wizard = {step, reauth};
  document.querySelectorAll(".step").forEach(d => d.hidden = +d.dataset.step !== step);
  $("stepLabel").textContent = reauth ? "Sign in again"
    : `Step ${step} of 4 · ${STEP_NAMES[step - 1]}`;
  $("setup").hidden = false; $("main").hidden = true; $("where").hidden = true;
  if (step === 1 && !$("url").value && state?.base_url) $("url").value = state.base_url;
  if (step === 2) {
    $("signinWindow").hidden = !state?.window;
    $("otherWays").open = !state?.window;
    $("backToUrl").hidden = reauth;
    $("signinMsg").textContent = ""; $("manualMsg").textContent = "";
  }
  if (step === 3) {
    if (!$("folder").value) $("folder").value = state.archive_dir;
    $("pickFolder").hidden = !state.window;
  }
  if (step === 4) loadSetupCourses();
  (document.querySelector(`.step[data-step="${step}"] input`) || $("setup")).focus?.();
}
async function signedIn() {
  state = await api("/api/state");
  if (wizard.reauth || state.setup_done) { wizard = null; refresh(); }
  else showStep(3);
}
$("toSignIn").onclick = async () => {
  if (!$("url").value.trim()) { $("urlMsg").textContent = "Enter your Canvas address."; return; }
  $("urlMsg").textContent = ""; showStep(2); };
$("url").onkeydown = e => { if (e.key === "Enter") $("toSignIn").click(); };
$("backToUrl").onclick = () => showStep(1);
$("openSignIn").onclick = async () => {
  const r = await api("/api/signin", {url: $("url").value || state.base_url});
  if (r.error) { $("signinMsg").textContent = r.error; return; }
  $("openSignIn").disabled = true;
  for (;;) {
    const s = await api("/api/state");
    $("signinMsg").textContent = s.signin.message;
    if (s.signin.state !== "waiting") break;
    await new Promise(res => setTimeout(res, 1000));
  }
  $("openSignIn").disabled = false;
  const s = await api("/api/state");
  if (s.signin.state === "done") signedIn();
};
$("saveManual").onclick = async () => {
  $("manualMsg").textContent = "Checking with Canvas…";
  const file = $("cookiesFile").files[0];
  const r = await api("/api/login", {url: $("url").value || state.base_url, token: $("token").value,
    canvas_session: $("cSession").value, csrf_token: $("cCsrf").value,
    cookies_txt: file ? await file.text() : ""});
  if (r.error) { $("manualMsg").textContent = r.error; return; }
  ["token", "cSession", "cCsrf", "cookiesFile"].forEach(id => $(id).value = "");
  $("manualMsg").textContent = ""; signedIn(); };
$("backToSignIn").onclick = () => showStep(2);
$("pickFolder").onclick = async () => {
  const r = await api("/api/choose-folder", {});
  if (r.path) $("folder").value = r.path;
  $("folderMsg").textContent = r.error || ""; };
$("toCourses").onclick = async () => {
  const r = await api("/api/setup", {archive_dir: $("folder").value});
  if (r.error) { $("folderMsg").textContent = r.error; return; }
  $("folderMsg").textContent = ""; state = await api("/api/state"); showStep(4); };
$("backToFolder").onclick = () => showStep(3);
async function loadSetupCourses() {
  const list = $("setupCourses");
  list.innerHTML = '<li class="muted">Asking Canvas for your courses…</li>';
  const r = await api("/api/courses");
  if (r.error) { list.innerHTML = '<li class="error">Canvas didn\'t send your courses: ' + esc(r.error) + "</li>"; return; }
  list.innerHTML = r.courses.map(c => `<li><label class="row"><input type="checkbox" data-setup-cid="${c.id}"
    ${c.included ? "checked" : ""}> ${esc(c.name)} <span class="muted small">${esc(c.term || "")}</span></label></li>`).join("")
    || '<li class="muted">Canvas lists no courses for this account.</li>';
}
$("finish").onclick = async () => {
  const off = [...document.querySelectorAll("[data-setup-cid]")].filter(b => !b.checked).map(b => +b.dataset.setupCid);
  await api("/api/settings", {excluded_courses: off});
  wizard = null; await refresh(); start(null); };
$("signInAgain").onclick = () => showStep(2, true);
$("saveSettings").onclick = async () => {
  const r = await api("/api/settings", {download_youtube: $("sYoutube").checked, lecture_audio: $("sAudio").checked, markdown_copies: $("sMarkdown").checked, office_pdf_copies: $("sOfficePdf").checked,
    transcribe_lectures: $("sTranscribe").checked, whisper_path: $("sWhisper").value,
    whisper_model: $("sWhisperModel").value, whisper_language: $("sWhisperLang").value, max_file_mb: parseInt($("sMaxMB").value) || 0,
    studio: $("sStudio").checked ? "downloadWhenPermitted" : "embedOnly",
    max_video_height: parseInt($("sHeight").value) || 720,
    daily_sync_at: $("sDaily").checked ? ($("sDailyAt").value || "07:30") : ""});
  $("updateMsg").textContent = r.error || "Settings saved."; refresh(); };
let t;
$("q").oninput = () => { clearTimeout(t); t = setTimeout(async () => {
  const q = $("q").value.trim(); if (!q) { $("hits").innerHTML = ""; return; }
  const r = await api("/api/search?q=" + encodeURIComponent(q));
  $("hits").innerHTML = r.hits.map(h => `<li class="hit"><a href="/archive/${encodeURI(h.path).replace(/#/g, '%23').replace(/\?/g, '%3F')}" target="_blank">${esc(h.title)}</a>
    <span class="chip">${esc(h.kind)}</span><span class="row-sub muted">${h.snippet}</span></li>`).join("")
    || '<li class="muted">No results.</li>'; }, 250); };
async function checkForUpdate(quiet) {
  const u = await api("/api/update");
  if (u.state === "newer") {
    $("updateText").textContent = u.message; $("updateLink").href = u.url; $("update").hidden = false;
  }
  if (!quiet) { $("updateMsg").innerHTML = esc(u.message) + (u.state === "current" ? "" :
    ' <a href="' + esc(u.url) + '" target="_blank" rel="noopener">Open the releases page</a>'); }
}
$("checkUpdate").onclick = () => checkForUpdate(false);
refresh().then(() => { if (busy) poll(); checkForUpdate(true); });
