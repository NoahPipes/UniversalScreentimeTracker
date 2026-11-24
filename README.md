# Universal Screentime Tracker

Tracks screen time on my Android phone and Windows PC and shows it on one passphrase-protected
page at **https://screentime.noahpipes.dev**, so someone else can keep me accountable.

```
 Galaxy S23 (Android app) ──────┐  hourly: apps, websites, hours, unlocks
 Windows PC (agent.ps1) ────────┼──► Cloudflare Worker + D1 ──► dashboard (passphrase login)
 Chrome / Edge / Brave (ext.) ──┘  every 10 min: websites
```

| Folder     | What it is |
|------------|------------|
| `worker/`  | Cloudflare Worker: the Tailwind dashboard, the login, and the upload API. Data lives in Cloudflare D1. |
| `android/` | Kotlin app. Reads per-app foreground time and unlocks with `UsageStatsManager` and uploads hourly with WorkManager. An optional accessibility service records which website each browser is on. |
| `windows/` | PowerShell agent. Records the foreground app every 5 s (skipping idle and locked time) and uploads every 10 min. Runs hidden at logon. |
| `browser-extension/` | Chrome/Edge/Brave extension. Records time on the active tab's website and uploads every 10 min. |

## What the dashboard shows

Filter by **Today / 7 days / 30 days** and by device. Everything is split into phone (blue) and PC (orange).

- Total (or daily average) with the change against the previous period, and the phone/PC split
- Phone and PC time, phone unlocks, and the busiest hour
- Time by hour (today) or by day (7/30 days, with the average marked), plus a table view
- Time of day: average use for each hour across the range
- Categories (Social, Video, Games, Messaging, Productivity, Music, Shopping, Browsing), apps, and websites

Websites are a breakdown of browser time, so they aren't added to the totals again.
Only domains are recorded (`youtube.com`), never full URLs, page titles, or what you type.

## How it works

- **Viewing:** the dashboard asks for the passphrase. The Worker checks it on the server (it is
  never in the page), then sets a signed, HttpOnly cookie that lasts 30 days. Case and surrounding
  spaces are ignored. After 10 wrong guesses from one IP in 15 minutes (or 100 overall in an hour),
  logins are refused for a while.
- **Uploading:** each device has its own random token, separate from the passphrase. Only a hash of
  it is stored. Devices upload running totals per app per day, so re-sending is harmless.
- **Accountability:** the dashboard shows when each device last synced. A device that stops reporting
  (app uninstalled, agent removed, sync turned off) turns orange.

## 1. Deploy the backend (once)

Needs Node 18+ and a Cloudflare account that has the `noahpipes.dev` zone.

```bash
cd worker
npm install
npx wrangler login
npx wrangler d1 create screentime
```

Copy the `database_id` it prints into `worker/wrangler.toml`, then:

```bash
npm run migrate:remote
npx wrangler secret put PASSPHRASE       # type the passphrase when prompted
npx wrangler secret put SESSION_SECRET   # paste a long random string, e.g. from: openssl rand -base64 32
npm run deploy
```

`custom_domain = true` in `wrangler.toml` creates the DNS record and certificate for
`screentime.noahpipes.dev` automatically.

The passphrase is a Cloudflare secret, not part of this repo. To change it later, run
`npx wrangler secret put PASSPHRASE` again. That also logs out everyone who is signed in.

**Updating:** after pulling new changes, run `npm run migrate:remote` and then `npm run deploy`.
Existing data is kept.

## 2. Register each device

```bash
cd worker
npm run add-device -- "Galaxy S23" android
npm run add-device -- "Desktop PC" windows
```

Each command prints a token starting with `st_`. Copy it straight onto the device; it isn't stored
anywhere you can read it back. If one leaks, delete that device row in D1 and register a new one.

## 3. Android (Galaxy S23)

1. Open `android/` in Android Studio and let it sync Gradle.
2. Sideload it as described before: Developer options → USB debugging, turn Auto Blocker off
   temporarily, plug in, press **Run**.
3. In the app: paste the device token, tap **Save and sync**.
4. Tap **Grant usage access** and switch on *Screentime Sync*.
5. Tap **Battery: set to Unrestricted** → Battery → **Unrestricted**. Samsung stops background
   work otherwise.
6. Turn Auto Blocker back on.

The app shows today's top apps and the last sync result so you can check it's working.

**Website tracking on the phone (optional).** Android doesn't let apps see browser URLs, so this
uses an accessibility service that reads only the address bar of Chrome, Samsung Internet, Edge,
Brave, Firefox and DuckDuckGo. Tap **Website tracking** in the app and turn on *Screentime website
tracking*. Because the app is sideloaded, Android 13+ greys the switch out at first: go to
Settings → Apps → Screentime Sync → ⋮ → **Allow restricted settings**, then turn it on.
Browsers change their layouts now and then, so if websites stop appearing, the address-bar ids in
`SiteWatcherService.kt` may need updating.

## 4. Windows

In PowerShell, from the `windows/` folder (no admin needed):

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Token st_xxxxxxxxxxxx
```

This copies the agent to `%LOCALAPPDATA%\ScreentimeAgent`, checks the token with the server, and
registers a scheduled task called **ScreentimeAgent** that starts at logon with no window and
restarts itself if it stops.

- What counts: the app in the foreground while you're active. Time with no keyboard or mouse input
  for 5 minutes, or with the screen locked, is not counted. (So a video watched without touching
  anything stops counting after 5 minutes.)
- Logs: `%LOCALAPPDATA%\ScreentimeAgent\agent.log`
- The installer waits up to 30 seconds for the agent to start and prints whether it did. If it
  doesn't, it tries a plainer hidden launch, and if that fails it shows the error.
- See what the agent sees (foreground app, idle time, minutes tracked) and any error, in the window:
  `powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ScreentimeAgent\agent.ps1" -Console`
  (close the scheduled one first with `Stop-ScheduledTask ScreentimeAgent`).
- Check on it: `powershell -ExecutionPolicy Bypass -File .\status.ps1` shows whether the task is
  installed, the agent is running, the server is reachable, and the last log lines.
- Update: pull the repo and run `install.ps1` again with the same token; it stops the old agent first.
- Remove: `powershell -ExecutionPolicy Bypass -File .\uninstall.ps1`

## 5. Browsers on the PC (website tracking)

Register one device per browser you use, e.g. `npm run add-device -- "PC Chrome" browser`. Then in
Chrome, Edge or Brave:

1. Open `chrome://extensions` (`edge://extensions` in Edge) and turn on **Developer mode**.
2. Click **Load unpacked** and pick the `browser-extension` folder. Keep the folder where it is;
   the browser loads it from there.
3. Click the extension's icon, paste that browser's token, and press **Save and sync**.

It counts time only while the browser window is focused and you've been active in the last
5 minutes. Incognito isn't tracked unless you allow the extension there. Firefox isn't supported
(it only runs unsigned extensions until restart).

## Local development

```bash
cd worker
printf 'PASSPHRASE=local-test\nSESSION_SECRET=dev\n' > .dev.vars   # git-ignored
npm run migrate:local
npm run add-device -- "Test PC" windows --local
npm run dev                                                     # http://localhost:8787
```

`npm run dev` and `npm run deploy` build the Tailwind CSS first (`npm run build:css`); the
generated `src/dashboard.css` is git-ignored. To point the extension at a local server, change
`host_permissions` in its `manifest.json` and the server in its settings.

## API

| Method | Path | Auth | Purpose |
|--------|------|------|---------|
| `GET`  | `/` | none | Dashboard page |
| `POST` | `/api/login` | `{ "passphrase": "…" }` | Sets the session cookie |
| `POST` | `/api/logout` | cookie | Clears it |
| `GET`  | `/api/summary?from=YYYY-MM-DD&to=YYYY-MM-DD` | cookie | Devices and per-app usage |
| `POST` | `/api/ingest` | `Authorization: Bearer st_…` | Device upload (below) |

```json
{ "days": [ { "day": "2026-11-24",
              "apps":  [ { "id": "com.instagram.android", "name": "Instagram", "seconds": 2700 } ],
              "sites": [ { "domain": "youtube.com", "seconds": 1200 } ],
              "hours": [0, 0, 0, 0, 0, 0, 0, 120, 900, "… 24 entries, seconds per hour"],
              "unlocks": 42 } ] }
```

`day` is the device's local date and every number is the running total so far that day. All
fields except `day` are optional. Site entries that aren't a public hostname (like `localhost`)
are skipped.
