# Universal Screentime Tracker

Tracks screen time on my Android phone and Windows PC and shows it on one passphrase-protected
page at **https://screentime.noahpipes.dev**, so someone else can keep me accountable.

```
 Galaxy S23 (Android app) ──┐  hourly
                            ├──► Cloudflare Worker + D1 ──► dashboard (passphrase login)
 Windows PC (agent.ps1)  ───┘  every 10 min
```

| Folder     | What it is |
|------------|------------|
| `worker/`  | Cloudflare Worker: the dashboard page, the login, and the upload API. Data lives in Cloudflare D1. |
| `android/` | Kotlin app. Reads per-app foreground time with `UsageStatsManager` and uploads it hourly with WorkManager. |
| `windows/` | PowerShell agent. Records the foreground app every 5 s (skipping idle and locked time) and uploads every 10 min. Runs hidden at logon. |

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
- Remove: `powershell -ExecutionPolicy Bypass -File .\uninstall.ps1`

## Local development

```bash
cd worker
printf 'PASSPHRASE=local-test\nSESSION_SECRET=dev\n' > .dev.vars   # git-ignored
npm run migrate:local
npm run add-device -- "Test PC" windows --local
npm run dev                                                     # http://localhost:8787
```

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
              "apps": [ { "id": "com.instagram.android", "name": "Instagram", "seconds": 2700 } ] } ] }
```

`day` is the device's local date and `seconds` is that app's total so far that day.
