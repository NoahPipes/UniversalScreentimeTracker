-- Time per website (domain only, never full URLs), per device and local day.
CREATE TABLE web_usage (
  device_id  TEXT NOT NULL REFERENCES devices(id),
  day        TEXT NOT NULL,
  domain     TEXT NOT NULL,
  seconds    INTEGER NOT NULL,
  PRIMARY KEY (device_id, day, domain)
);
CREATE INDEX web_usage_day ON web_usage(day);

-- Per-day extras: seconds of use in each hour of the day (JSON array of 24) and phone unlocks.
CREATE TABLE day_stats (
  device_id  TEXT NOT NULL REFERENCES devices(id),
  day        TEXT NOT NULL,
  hours      TEXT,
  unlocks    INTEGER,
  PRIMARY KEY (device_id, day)
);
CREATE INDEX day_stats_day ON day_stats(day);
