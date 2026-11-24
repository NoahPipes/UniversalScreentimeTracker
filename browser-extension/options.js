const $ = (id) => document.getElementById(id);
const DEFAULT_SERVER = "https://screentime.noahpipes.dev";

function fmt(sec) {
  const h = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60);
  return h ? `${h}h ${m}m` : `${m}m`;
}

async function refresh() {
  const { server, token, lastSync, lastResult, totals } = await chrome.storage.local.get(["server", "token", "lastSync", "lastResult", "totals"]);
  $("server").value = server || DEFAULT_SERVER;
  $("token").value = token || "";
  const today = new Date().toLocaleDateString("en-CA");
  const top = Object.entries((totals || {})[today] || {}).sort((a, b) => b[1] - a[1]).slice(0, 5);
  $("status").textContent =
    `Last sync: ${lastSync ? new Date(lastSync).toLocaleTimeString() : "never"}${lastResult ? ` (${lastResult})` : ""}` +
    (top.length ? "\n\nToday:\n" + top.map(([d, s]) => `${d}  ${fmt(s)}`).join("\n") : "");
}

$("save").addEventListener("click", async () => {
  const server = $("server").value.trim().replace(/\/+$/, "") || DEFAULT_SERVER;
  await chrome.storage.local.set({ server, token: $("token").value.trim() });
  $("status").textContent = "Syncing…";
  await chrome.runtime.sendMessage({ type: "sync-now" });
  refresh();
});

refresh();
