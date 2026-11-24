// Screentime Sites: counts time on the active tab's website while the browser window is
// focused and you're not idle, then uploads per-domain daily totals.
//
// Only the domain (e.g. "youtube.com") is stored or sent, never full URLs or page titles.
// Incognito windows are not tracked unless you allow the extension there.

const DEFAULT_SERVER = "https://screentime.noahpipes.dev";
const IDLE_SECONDS = 5 * 60;
const MAX_STEP_MS = 2 * 60 * 1000; // cap on any one gap so sleep/suspend isn't counted
const KEEP_DAYS = 3;

chrome.idle.setDetectionInterval(IDLE_SECONDS);

function localDay(ts) {
  return new Date(ts).toLocaleDateString("en-CA"); // YYYY-MM-DD in local time
}

function domainOf(url) {
  try {
    const u = new URL(url);
    if (u.protocol !== "http:" && u.protocol !== "https:") return null;
    const host = u.hostname.replace(/^www\./, "").toLowerCase();
    return host.includes(".") ? host : null; // skip localhost, intranet names, etc.
  } catch {
    return null;
  }
}

async function currentDomain() {
  const state = await chrome.idle.queryState(IDLE_SECONDS);
  if (state !== "active") return null;
  const win = await chrome.windows.getLastFocused({ windowTypes: ["normal"] }).catch(() => null);
  if (!win || !win.focused) return null; // another app is in front
  const [tab] = await chrome.tabs.query({ active: true, windowId: win.id });
  return tab && tab.url ? domainOf(tab.url) : null;
}

// Every event runs through this queue so storage updates never interleave.
let queue = Promise.resolve();
function serial(fn) {
  queue = queue.then(fn, fn).catch((e) => console.warn("screentime:", e));
  return queue;
}

// Credit time since the last checkpoint to the domain that was active, then re-check what's active now.
function checkpoint() {
  return serial(async () => {
    const now = Date.now();
    const { cur, totals = {} } = await chrome.storage.local.get(["cur", "totals"]);
    if (cur && cur.domain) {
      const step = Math.min(Math.max(0, now - cur.last), MAX_STEP_MS);
      if (step > 0) {
        const day = localDay(now);
        totals[day] = totals[day] || {};
        totals[day][cur.domain] = (totals[day][cur.domain] || 0) + step / 1000;
      }
    }
    const domain = await currentDomain();
    const cutoff = localDay(now - (KEEP_DAYS - 1) * 86400000);
    for (const d of Object.keys(totals)) if (d < cutoff) delete totals[d];
    await chrome.storage.local.set({ cur: domain ? { domain, last: now } : null, totals });
  });
}

async function sync() {
  await checkpoint();
  return serial(async () => {
    const { server = DEFAULT_SERVER, token, totals = {}, lastSyncedDay } = await chrome.storage.local.get(["server", "token", "totals", "lastSyncedDay"]);
    if (!token) return;
    const today = localDay(Date.now());
    const yesterday = localDay(Date.now() - 86400000);
    const sendDays = lastSyncedDay !== today && totals[yesterday] ? [yesterday, today] : [today];
    const days = sendDays.map((day) => ({
      day,
      sites: Object.entries(totals[day] || {})
        .map(([domain, s]) => ({ domain, seconds: Math.round(s) }))
        .filter((x) => x.seconds >= 1),
    }));
    try {
      const res = await fetch(`${server}/api/ingest`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${token}` },
        body: JSON.stringify({ days }),
      });
      await chrome.storage.local.set({
        lastSync: Date.now(),
        lastResult: res.ok ? "OK" : res.status === 401 ? "token rejected" : `server error ${res.status}`,
        ...(res.ok ? { lastSyncedDay: today } : {}),
      });
    } catch (e) {
      await chrome.storage.local.set({ lastResult: `network error: ${e.message}` });
    }
  });
}

function setup() {
  chrome.alarms.create("tick", { periodInMinutes: 0.5 });
  chrome.alarms.create("sync", { periodInMinutes: 10, delayInMinutes: 1 });
}

chrome.runtime.onInstalled.addListener(setup);
chrome.runtime.onStartup.addListener(setup);

chrome.alarms.onAlarm.addListener((a) => {
  if (a.name === "tick") checkpoint();
  if (a.name === "sync") sync();
});
chrome.tabs.onActivated.addListener(() => checkpoint());
chrome.tabs.onUpdated.addListener((_id, change, tab) => {
  if (tab.active && change.url) checkpoint();
});
chrome.windows.onFocusChanged.addListener(() => checkpoint());
chrome.idle.onStateChanged.addListener(() => checkpoint());

chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  if (msg && msg.type === "sync-now") {
    sync().then(() => reply({ ok: true }));
    return true;
  }
});
