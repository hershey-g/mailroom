-- Mailroom push server schema.

-- One row per paired iPhone.
CREATE TABLE devices (
  id          TEXT PRIMARY KEY,
  secret_hash TEXT NOT NULL,            -- SHA-256 (hex) of the device secret; the secret itself is never stored
  name        TEXT NOT NULL DEFAULT '',
  apns_token  TEXT,                     -- NULL until registered, and again after APNs says 410 / BadDeviceToken
  apns_env    TEXT,                     -- 'production' | 'development'; NULL = APNS_ENV
  badge       INTEGER NOT NULL DEFAULT 0, -- last badge sent
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  dead_at     INTEGER                   -- set when APNs rejected the token
);

-- Which accounts each device wants alerts for, with its label.
CREATE TABLE device_accounts (
  device_id TEXT NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  email     TEXT NOT NULL,
  label     TEXT NOT NULL DEFAULT '',
  alerts    INTEGER NOT NULL DEFAULT 1,
  position  INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (device_id, email)
);
CREATE INDEX device_accounts_email ON device_accounts(email);

-- One row per connected Google account.
CREATE TABLE accounts (
  email         TEXT PRIMARY KEY,       -- lower case
  refresh_token TEXT NOT NULL,          -- AES-GCM ciphertext, never plain
  history_id    TEXT,
  watch_expires INTEGER,
  unread        INTEGER NOT NULL DEFAULT 0, -- Primary unread threads in the inbox
  status        TEXT NOT NULL DEFAULT 'ok', -- 'ok' | 'reconnect'
  updated_at    INTEGER NOT NULL
);

-- Message ids already alerted, so Pub/Sub redeliveries never alert twice.
CREATE TABLE seen (
  email      TEXT NOT NULL,
  message_id TEXT NOT NULL,
  at         INTEGER NOT NULL,
  PRIMARY KEY (email, message_id)
);
CREATE INDEX seen_at ON seen(at);

-- One-time pairing codes (hash only).
CREATE TABLE pair_codes (
  code_hash  TEXT PRIMARY KEY,
  expires_at INTEGER NOT NULL
);

-- Small fixed-window counters (failed pairing attempts).
CREATE TABLE throttle (
  bucket   TEXT PRIMARY KEY,
  count    INTEGER NOT NULL,
  reset_at INTEGER NOT NULL
);
