import { createHash } from "node:crypto";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { DatabaseSync } from "node:sqlite";

export function createOfflineLimiter(filename, namespace) {
  mkdirSync(dirname(filename), { recursive: true });
  const db = new DatabaseSync(filename);
  db.exec(`
    PRAGMA busy_timeout = 200;
    PRAGMA journal_mode = WAL;
    CREATE TABLE IF NOT EXISTS rate_limit (
      identity TEXT PRIMARY KEY, count INTEGER NOT NULL, expires_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS rate_limit_expiry ON rate_limit(expires_at);
  `);
  const cleanup = db.prepare("DELETE FROM rate_limit WHERE expires_at <= ?");
  const read = db.prepare("SELECT 1");
  const increment = db.prepare(`
    INSERT INTO rate_limit (identity, count, expires_at) VALUES (?, 1, ?)
    ON CONFLICT(identity) DO UPDATE SET
      count = CASE WHEN expires_at <= ? THEN 1 ELSE count + 1 END,
      expires_at = CASE WHEN expires_at <= ? THEN excluded.expires_at ELSE expires_at END
    RETURNING count, expires_at
  `);
  let nextCleanup = 0;
  return {
    async ready() { return Boolean(read.get()); },
    async take(ip, windowMs) {
      const now = Date.now();
      if (now >= nextCleanup) {
        cleanup.run(now);
        nextCleanup = now + 60000;
      }
      const identity = createHash("sha256").update(namespace).update("\0").update(ip).digest("hex");
      const result = increment.get(identity, now + windowMs, now, now);
      return { count: result.count, retryAfter: Math.max(1, Math.ceil((result.expires_at - now) / 1000)) };
    },
    close: () => db.close()
  };
}
