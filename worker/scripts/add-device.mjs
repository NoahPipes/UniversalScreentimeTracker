// Registers a device and prints its upload token (shown once; only a hash is stored).
//
//   npm run add-device -- "Galaxy S23" android            # production database
//   npm run add-device -- "PC Chrome" browser             # browser extension
//   npm run add-device -- "Desktop PC" windows --local    # local dev database
import { execFileSync } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";

const args = process.argv.slice(2);
const local = args.includes("--local");
const [name, platform] = args.filter((a) => !a.startsWith("--"));

if (!name || !["android", "windows", "browser"].includes(platform)) {
  console.error('Usage: npm run add-device -- "<device name>" <android|windows|browser> [--local]');
  process.exit(1);
}

const token = "st_" + randomBytes(24).toString("base64url");
const tokenHash = createHash("sha256").update(token).digest("hex");
const id = randomUUID();
const sqlString = (s) => "'" + s.replace(/'/g, "''") + "'";
const sql =
  "INSERT INTO devices (id, name, platform, token_hash, created_at) VALUES (" +
  [sqlString(id), sqlString(name.slice(0, 80)), sqlString(platform), sqlString(tokenHash), Math.floor(Date.now() / 1000)].join(", ") +
  ");";

// Run wrangler's JS entry point with node directly so no shell has to re-quote the SQL.
const wrangler = fileURLToPath(new URL("../node_modules/wrangler/bin/wrangler.js", import.meta.url));
execFileSync(
  process.execPath,
  [wrangler, "d1", "execute", "screentime", local ? "--local" : "--remote", "--command", sql],
  { stdio: ["ignore", "ignore", "inherit"] }
);

console.log(`\nRegistered "${name}" (${platform}).`);
console.log(`Device token (copy it now, it is not stored anywhere):\n\n  ${token}\n`);
