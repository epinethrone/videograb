const body = document.body;
const statusEl = document.getElementById("status");
const showLogButton = document.getElementById("show-log");
const cancelButton = document.getElementById("cancel-download");
const qualitySelect = document.getElementById("quality");
const audioSelect = document.getElementById("audio");
const videoDetail = document.getElementById("video-detail");
const audioDetail = document.getElementById("audio-detail");
const audioBadge = document.getElementById("audio-badge");
const optionsRow = document.querySelector(".options");
const recentSection = document.getElementById("recent");
const recentList = document.getElementById("recent-list");
const recentEmpty = document.getElementById("recent-empty");
const clearRecentButton = document.getElementById("clear-recent");
const formatButtons = [document.getElementById("mp4"), document.getElementById("mp3")];

const PREFS = { quality: "videograb.quality", audio: "videograb.audio" };
// The helper keeps the last eight; the popover only shows the newest few.
const RECENT_LIMIT = 3;
const EASE_MORPH = "cubic-bezier(.32,.72,0,1)";

let pollTimer = null;
let lastFile = null;
let activeFormat = null;

async function activePage() {
  const tabs = await browser.tabs.query({ active: true, currentWindow: true });
  const url = tabs[0] && tabs[0].url;
  if (!url || !/^https?:/i.test(url)) throw new Error("No compatible page");
  return url;
}

function reduceMotion() {
  return Boolean(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
}

// Every animation here is decoration: the DOM is already in its final state
// before a frame is played, so a refused or interrupted animation costs nothing.
function animate(el, frames, options) {
  if (!el || typeof el.animate !== "function" || reduceMotion()) return null;
  return el.animate(frames, options);
}

function rowOf(format) {
  return document.getElementById(format === "mp3" ? "row-mp3" : "row-mp4");
}

function rowTitle(row) {
  return row.id === "row-mp3" ? "Audio" : "Video";
}

function parts(row) {
  return {
    main: row.querySelector(".row-main"),
    title: row.querySelector(".title"),
    detail: row.querySelector(".detail"),
    percent: row.querySelector(".percent"),
    fill: row.querySelector(".row-track .fill"),
  };
}

// The text is set first and only faded in afterwards, so a stopped or
// unsupported animation can never leave the label blank or stale.
function setText(el, text, animateIt) {
  if (!el) return;
  el.textContent = text;
  if (animateIt) animate(el, [{ opacity: 0 }, { opacity: 1 }], { duration: 160, easing: "ease-out" });
}

// The helper reports progress about twice a second, which reads as a jerky
// bar. The bar therefore eases towards a ceiling a few points ahead of the
// last report, never past 90 until the helper confirms the file is done, and
// never runs backwards. It stalls where the report stalls, then glides to 100
// when completion arrives.
const PROGRESS_TICK = 60;
const PROGRESS_TWEEN = 700;
const PROGRESS_LEAD = 4;
let progressTimer = null;
let shownProgress = 0;
let reportedProgress = 0;
let tweenFrom = 0;
let tweenStart = 0;
let tweenTo = 0;

function paintProgress() {
  const row = activeFormat ? rowOf(activeFormat) : null;
  if (!row) return;
  const shape = parts(row);
  shape.fill.style.width = shownProgress + "%";
  shape.percent.textContent = Math.round(shownProgress) + "%";
}

function progressCeiling() {
  if (reportedProgress > 90) return reportedProgress;
  return Math.min(90, reportedProgress + PROGRESS_LEAD);
}

// Every new ceiling starts a short ease-out from wherever the bar is, so two
// reports half a second apart read as one continuous movement.
function stepProgress() {
  if (!activeFormat) { stopProgress(); return; }
  const ceiling = progressCeiling();
  if (ceiling !== tweenTo) {
    tweenFrom = shownProgress;
    tweenStart = Date.now();
    tweenTo = ceiling;
  }
  const t = Math.min(1, (Date.now() - tweenStart) / PROGRESS_TWEEN);
  const eased = 1 - Math.pow(1 - t, 3);
  const next = tweenFrom + (tweenTo - tweenFrom) * eased;
  if (next > shownProgress) {
    shownProgress = Math.min(next, tweenTo);
    paintProgress();
  }
  if (shownProgress >= 100) stopProgress();
}

function startProgress() {
  stopProgress();
  shownProgress = 0;
  reportedProgress = 0;
  tweenFrom = 0;
  tweenStart = Date.now();
  tweenTo = 0;
  paintProgress();
  progressTimer = setInterval(stepProgress, PROGRESS_TICK);
}

function stopProgress() {
  if (progressTimer) { clearInterval(progressTimer); progressTimer = null; }
}

// Reported values only ever push the bar forwards; the ticker decides how the
// bar travels, so a late or shrinking report cannot make it jump back.
function setProgress(value) {
  reportedProgress = Math.max(reportedProgress, value);
}

// The pickers only change what a download will ask for, so their state lives
// in localStorage and is reflected in the rows' detail lines.
function restorePrefs() {
  const quality = localStorage.getItem(PREFS.quality);
  if (quality && qualitySelect.querySelector(`option[value="${quality}"]`)) qualitySelect.value = quality;
  const audio = localStorage.getItem(PREFS.audio);
  if (audio && audioSelect.querySelector(`option[value="${audio}"]`)) audioSelect.value = audio;
}

function syncDetails() {
  const quality = qualitySelect.value;
  const audio = audioSelect.value;
  audioBadge.textContent = audio.toUpperCase();
  // The card carrying a download shows its job or its result, so only the
  // idle card follows the pickers.
  if (activeFormat !== "mp4") {
    videoDetail.textContent = quality === "best"
      ? "Best available video and audio"
      : `Video up to ${quality}p`;
  }
  if (activeFormat !== "mp3") {
    audioDetail.textContent = `High-quality ${audio.toUpperCase()} file`;
  }
}

function setStatus(text, isError) {
  statusEl.textContent = text || "";
  statusEl.classList.toggle("is-error", Boolean(isError) && Boolean(text));
  showLogButton.hidden = !isError;
}

function relativeDate(value) {
  const then = Date.parse(value);
  if (Number.isNaN(then)) return "";
  const minutes = Math.round((Date.now() - then) / 60000);
  if (minutes < 1) return "Now";
  if (minutes < 60) return `${minutes}m`;
  const hours = Math.round(minutes / 60);
  if (hours < 24) return `${hours}h`;
  return `${Math.round(hours / 24)}d`;
}

function historyMeta(entry) {
  if (entry.format === "mp3") return String(entry.audio || "mp3").toUpperCase();
  return entry.quality && entry.quality !== "best" ? `${entry.quality}p` : "Best";
}

async function reveal(path) {
  if (!path) return;
  try { await browser.runtime.sendNativeMessage({ type: "reveal", path }); } catch (_) {}
}

async function loadHistory() {
  if (recentSection.classList.contains("is-clearing")) return;
  let entries = [];
  try {
    const reply = await browser.runtime.sendNativeMessage({ type: "history" });
    if (reply && Array.isArray(reply.entries)) entries = reply.entries;
  } catch (_) { return; }
  renderHistory(entries);
}

function renderHistory(entries) {
  recentList.textContent = "";
  entries.slice(0, RECENT_LIMIT).forEach((entry) => {
    if (!entry || typeof entry.file !== "string") return;
    const item = document.createElement("li");
    const row = document.createElement("button");
    row.type = "button";
    row.title = entry.file;
    const name = document.createElement("span");
    name.className = "name";
    name.textContent = entry.name || entry.file.split("/").pop();
    const meta = document.createElement("span");
    meta.className = "meta";
    meta.textContent = [historyMeta(entry), relativeDate(entry.date)].filter(Boolean).join(" · ");
    row.append(name, meta);
    row.addEventListener("click", () => reveal(entry.file));
    item.append(row);
    recentList.append(item);
  });
  syncRecentState();
}

// The section is always on screen; it either lists files or says the list is
// empty, and Clear only exists when there is something to clear.
function syncRecentState() {
  const hasRows = recentList.children.length > 0;
  clearRecentButton.hidden = !hasRows;
  recentEmpty.hidden = hasRows;
}

function resetRecent() {
  recentList.textContent = "";
  syncRecentState();
}

// Clearing forgets the list; the downloaded files themselves stay on disk.
// The rows drift up and fade one after another while the list folds shut.
// Clearing runs as a cascade: the rows fade and lift top to bottom while the
// list's real layout height shrinks, and the empty notice takes its place in
// the same motion. Animating layout (not just paint) is what lets the popover
// window follow the shrink instead of snapping at the end. The collapse
// target is applied from a timer AND the next frame, because Safari can
// throttle rAF inside a popover; whichever fires first wins.
function clearRecent() {
  if (recentSection.classList.contains("is-clearing")) return;
  const write = browser.runtime
    .sendNativeMessage({ type: "clearHistory" })
    .catch(() => {});
  const rows = Array.from(recentList.children);

  if (rows.length === 0) { write.then(resetRecent); return; }
  if (reduceMotion()) { write.then(resetRecent); return; }

  const listHeight = recentList.getBoundingClientRect().height;
  recentList.style.height = listHeight + "px";
  recentList.style.overflow = "hidden";
  recentSection.classList.add("is-clearing");
  clearRecentButton.disabled = true;
  rows.forEach((row, index) => { row.style.transitionDelay = index * 26 + "ms"; });

  // Measure the notice out of the flow so a zero-height box cannot report 0.
  recentEmpty.hidden = false;
  recentEmpty.style.position = "absolute";
  recentEmpty.style.visibility = "hidden";
  recentEmpty.style.height = "auto";
  const noticeHeight = recentEmpty.getBoundingClientRect().height;
  recentEmpty.style.position = "";
  recentEmpty.style.visibility = "";
  recentEmpty.style.height = "0px";
  recentEmpty.style.overflow = "hidden";
  recentEmpty.style.opacity = "0";

  let collapsed = false;
  const collapse = () => {
    if (collapsed) return;
    collapsed = true;
    recentList.style.height = "0px";
    recentEmpty.style.height = noticeHeight + "px";
    recentEmpty.style.opacity = ".85";
  };
  setTimeout(collapse, 0);
  if (typeof window.requestAnimationFrame === "function") {
    window.requestAnimationFrame(collapse);
  }

  let cleaned = false;
  const finish = () => {
    if (cleaned) return;
    cleaned = true;
    recentList.removeEventListener("transitionend", onTransitionEnd);
    clearTimeout(fallback);
    recentSection.classList.remove("is-clearing");
    rows.forEach((row) => { row.style.transitionDelay = ""; });
    recentList.style.height = "";
    recentList.style.overflow = "";
    recentEmpty.style.height = "";
    recentEmpty.style.overflow = "";
    recentEmpty.style.opacity = "";
    clearRecentButton.disabled = false;
    resetRecent();
  };
  const onTransitionEnd = (event) => {
    if (event.target === recentList && event.propertyName === "height") finish();
  };
  recentList.addEventListener("transitionend", onTransitionEnd);
  const fallback = setTimeout(finish, 700);
  write.then(() => {});
}

function busyDetail(format, quality, audio) {
  if (format === "mp3") return `Downloading ${audio.toUpperCase()}`;
  return quality === "best" ? "Downloading best quality" : `Downloading up to ${quality}p`;
}

// Only the clicked card changes: it grows a hairline progress bar and a live
// percentage. Every other control stays exactly where it is, and the idle card
// is dimmed and inert until the download ends.
function enterBusy(format, animateIt, detailText) {
  activeFormat = format;
  const row = rowOf(format);
  const other = rowOf(format === "mp3" ? "mp4" : "mp3");
  const shape = parts(row);
  body.classList.add("busy");
  row.classList.remove("is-done");
  row.classList.add("is-busy");
  shape.main.disabled = true;
  startProgress();
  cancelButton.hidden = false;
  if (detailText) setText(shape.detail, detailText, animateIt);
  const otherShape = parts(other);
  other.classList.add("is-locked");
  otherShape.main.disabled = true;
}

// Back to a plain chooser: the card shrinks to a normal row and the idle card
// wakes up, without anything else moving.
function showChooser() {
  stopPoll();
  stopProgress();
  const row = activeFormat ? rowOf(activeFormat) : null;
  body.classList.remove("busy");

  if (row) {
    const shape = parts(row);
    row.classList.remove("is-busy", "is-done");
    shape.main.disabled = false;
    shape.fill.style.width = "0%";
    shape.percent.textContent = "0%";
    shape.title.textContent = rowTitle(row);
  }

  activeFormat = null;
  cancelButton.hidden = true;
  [rowOf("mp4"), rowOf("mp3")].forEach((each) => {
    each.hidden = false;
    each.classList.remove("is-locked");
    parts(each).main.disabled = false;
  });
  optionsRow.hidden = false;
  setStatus("", false);
  syncDetails();
  loadHistory();
}

function stopPoll() {
  if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
}

function showDone(state) {
  stopPoll();
  lastFile = typeof state.file === "string" ? state.file : null;
  const row = activeFormat ? rowOf(activeFormat) : rowOf("mp4");
  const shape = parts(row);
  const name = lastFile ? lastFile.split("/").pop() : "Saved to Downloads/VideoGrab";

  row.classList.remove("is-busy");
  row.classList.add("is-done");
  shape.percent.textContent = "";
  setProgress(100); // the ticker glides the bar to 100 and then stops
  setText(shape.title, "Download complete", true);
  setText(shape.detail, name, true);
  shape.detail.title = lastFile || "";

  // The finished card is just a result now: no buttons, nothing to unfold.
  // The idle card wakes up so the other format can be fetched straight away,
  // and the new file shows up in Recent immediately.
  const other = rowOf(activeFormat === "mp3" ? "mp4" : "mp3");
  other.classList.remove("is-locked");
  parts(other).main.disabled = false;
  shape.main.disabled = false;
  cancelButton.hidden = true;
  loadHistory();
}

async function pollStatus() {
  let state;
  try {
    state = await browser.runtime.sendNativeMessage({ type: "status" });
  } catch (_) { return; }
  if (!state || !state.status || state.status === "idle") return;
  if (state.status === "downloading") {
    if (typeof state.progress === "number") {
      setProgress(state.progress);
    } else {
      const row = activeFormat ? rowOf(activeFormat) : null;
      if (row) setText(parts(row).detail, "Downloading in the background…", true);
    }
  } else if (state.status === "done") {
    showDone(state);
  } else if (state.status === "error") {
    showChooser();
    setStatus(typeof state.error === "string" ? state.error : "Download failed. Open the log for details.", true);
  } else if (state.status === "cancelled") {
    showChooser();
    setStatus("Download cancelled.", false);
  }
}

async function download(format) {
  if (activeFormat) {
    const current = rowOf(activeFormat);
    // A running download wins. A finished result steps aside, either for the
    // other format or because its own card was tapped.
    if (!current.classList.contains("is-done")) return;
    const sameCard = current === rowOf(format);
    showChooser();
    if (sameCard) return;
  }
  const quality = qualitySelect.value || "best";
  const audio = audioSelect.value || "mp3";
  let url;
  try {
    url = await activePage();
  } catch (_) {
    setStatus("Open a video page first, then try again.", false);
    return;
  }

  enterBusy(format, true, busyDetail(format, quality, audio));
  try {
    await browser.runtime.sendNativeMessage({ type: "download", url, format, quality, audio });
  } catch (_) {
    showChooser();
    setStatus("Open a video page first, then try again.", false);
    return;
  }
  stopPoll();
  pollTimer = setInterval(pollStatus, 500);
}

// Reopening the popover during a download should show that download instead
// of a fresh chooser. A state file older than 45s belongs to a run that ended
// without writing a result, so it is not resumed.
async function resumeIfBusy() {
  let state;
  try {
    state = await browser.runtime.sendNativeMessage({ type: "status" });
  } catch (_) { return; }
  resumeFromState(state);
}

function resumeFromState(state) {
  if (!state || state.status !== "downloading") return;
  if (typeof state.age === "number" && state.age > 45) return;
  if (activeFormat) return;
  enterBusy(state.format === "mp3" ? "mp3" : "mp4", false, "Downloading in the background…");
  if (typeof state.progress === "number") setProgress(state.progress);
  stopPoll();
  pollTimer = setInterval(pollStatus, 500);
}

// Opening the popover costs one native message: the helper answers status and
// history together, so the popup paints with the right state immediately.
async function init() {
  let reply;
  try {
    reply = await browser.runtime.sendNativeMessage({ type: "init" });
  } catch (_) { return; }
  if (!reply) return;
  renderHistory(Array.isArray(reply.entries) ? reply.entries : []);
  resumeFromState(reply);
}

formatButtons.forEach((button) => {
  button.addEventListener("click", () => download(button.id));
});
clearRecentButton.addEventListener("click", clearRecent);
showLogButton.addEventListener("click", async () => {
  try { await browser.runtime.sendNativeMessage({ type: "revealLog" }); } catch (_) {}
});
cancelButton.addEventListener("click", async () => {
  cancelButton.hidden = true;
  setStatus("Cancelling…", false);
  try { await browser.runtime.sendNativeMessage({ type: "cancel" }); } catch (_) {}
});
qualitySelect.addEventListener("change", () => {
  localStorage.setItem(PREFS.quality, qualitySelect.value);
  syncDetails();
});
audioSelect.addEventListener("change", () => {
  localStorage.setItem(PREFS.audio, audioSelect.value);
  syncDetails();
});

restorePrefs();
syncDetails();
init();
