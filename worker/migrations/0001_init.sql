CREATE TABLE devices (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  platform    TEXT NOT NULL,
  token_hash  TEXT NOT NULL UNIQUE,
  created_at  INTEGER NOT NULL,
  last_seen   INTEGER
);

-- One row per device, local calendar day and app. Clients send running totals for the day.
CREATE TABLE usage (
  device_id  TEXT NOT NULL REFERENCES devices(id),
  day        TEXT NOT NULL,
  app_id     TEXT NOT NULL,
  app_name   TEXT NOT NULL,
  seconds    INTEGER NOT NULL,
  PRIMARY KEY (device_id, day, app_id)
);
CREATE INDEX usage_day ON usage(day);

CREATE TABLE login_failures (
  ip  TEXT NOT NULL,
  ts  INTEGER NOT NULL
);
CREATE INDEX login_failures_ts ON login_failures(ts);
