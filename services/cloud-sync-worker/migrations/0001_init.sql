-- Orbit Cloud Sync (Cloudflare D1) Schema v1
-- Zero-knowledge storage: `vaults.envelope_json` stores only client-side AES-256-GCM ciphertext.

CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  primary_provider TEXT NOT NULL,
  login TEXT NOT NULL,
  name TEXT,
  email TEXT,
  avatar_url TEXT,
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS user_identities (
  provider TEXT NOT NULL,
  provider_user_id TEXT NOT NULL,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  provider_login TEXT NOT NULL,
  provider_email TEXT,
  created_at_ms INTEGER NOT NULL,
  PRIMARY KEY (provider, provider_user_id)
);

CREATE INDEX IF NOT EXISTS idx_user_identities_user_id
  ON user_identities(user_id);

CREATE TABLE IF NOT EXISTS login_flows (
  flow_id TEXT PRIMARY KEY,
  poll_secret_hash TEXT NOT NULL,
  oauth_state_hash TEXT NOT NULL UNIQUE,
  provider TEXT NOT NULL,
  pkce_verifier TEXT,
  device_label TEXT,
  status TEXT NOT NULL,
  user_id TEXT,
  issued_session_token TEXT,
  error_message TEXT,
  created_at_ms INTEGER NOT NULL,
  expires_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_login_flows_expires_at
  ON login_flows(expires_at_ms);

CREATE TABLE IF NOT EXISTS sessions (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  auth_provider TEXT NOT NULL,
  device_label TEXT,
  created_at_ms INTEGER NOT NULL,
  last_used_at_ms INTEGER NOT NULL,
  expires_at_ms INTEGER NOT NULL,
  revoked_at_ms INTEGER
);

CREATE INDEX IF NOT EXISTS idx_sessions_user_id
  ON sessions(user_id);

CREATE TABLE IF NOT EXISTS vaults (
  user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  envelope_json TEXT NOT NULL,
  etag TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 1,
  updated_at_ms INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS auto_unlock_keys (
  user_id TEXT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  envelope_json TEXT NOT NULL,
  updated_at_ms INTEGER NOT NULL
);
