-- Short-lived, opaque Quick Tunnel recovery hints. No account or host IDs.
CREATE TABLE IF NOT EXISTS relay_routes (
  slot TEXT PRIMARY KEY,
  ciphertext TEXT NOT NULL,
  issued_at_ms INTEGER NOT NULL,
  writer_bucket TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS relay_routes_expiry ON relay_routes(issued_at_ms);
CREATE INDEX IF NOT EXISTS relay_routes_bucket ON relay_routes(writer_bucket);
