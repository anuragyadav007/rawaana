import { createServer } from "node:http";
import { createHash, randomBytes, randomUUID, scrypt, timingSafeEqual } from "node:crypto";
import { promisify } from "node:util";
import { DatabaseSync } from "node:sqlite";
import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { createHubManagerHandler } from "./hub-managers.mjs";

const filename = process.env.IDENTITY_SQLITE_PATH ?? ":memory:";
if (filename !== ":memory:") mkdirSync(dirname(filename), { recursive: true });
const db = new DatabaseSync(filename);
db.exec(`
  PRAGMA journal_mode = WAL;
  PRAGMA busy_timeout = 1000;
  PRAGMA foreign_keys = ON;
  CREATE TABLE IF NOT EXISTS admin_accounts (
    id TEXT PRIMARY KEY, email TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
    role TEXT NOT NULL CHECK(role IN ('super_admin', 'admin', 'staff')), password_hash TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS admin_sessions (
    token_hash TEXT PRIMARY KEY, account_id TEXT NOT NULL REFERENCES admin_accounts(id), expires_at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS admin_sessions_expiry ON admin_sessions(expires_at);
`);
const accountColumns = new Set(db.prepare("PRAGMA table_info(admin_accounts)").all().map(column => column.name));
for (const field of ["phone", "job_title"]) {
  if (!accountColumns.has(field)) db.exec(`ALTER TABLE admin_accounts ADD COLUMN ${field} TEXT NOT NULL DEFAULT ''`);
}

const emailPattern = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const key = promisify(scrypt);
const tokenHash = token => createHash("sha256").update(token).digest("hex");
const normalizeEmail = value => typeof value === "string" ? value.trim().toLowerCase() : "";
const passwordValid = value => typeof value === "string" && value.length >= 12 && value.length <= 128;
const getAccount = db.prepare("SELECT * FROM admin_accounts WHERE email = ?");
const insertAccount = db.prepare("INSERT OR IGNORE INTO admin_accounts (id, email, name, role, password_hash) VALUES (?, ?, ?, ?, ?)");
const getAccountById = db.prepare("SELECT * FROM admin_accounts WHERE id = ?");
const publicAccount = ({ id, email, name, role, phone = "", job_title = "" }) =>
  ({ id, email, name, role, phone, jobTitle: job_title });

async function matchesPassword(password, hash) {
  if (typeof password !== "string" || password.length > 128) return false;
  const [salt, expected] = hash.split(":");
  return timingSafeEqual(await key(password, salt, 64), Buffer.from(expected, "hex"));
}

async function passwordHash(password) {
  const salt = randomBytes(16).toString("hex");
  return salt + ":" + (await key(password, salt, 64)).toString("hex");
}

const dummyHash = await passwordHash(randomBytes(24).toString("hex"));
const masterEmail = normalizeEmail(process.env.ADMIN_MASTER_EMAIL);
const masterPassword = process.env.ADMIN_MASTER_PASSWORD;
if (masterEmail || masterPassword) {
  if (masterEmail.length > 254 || !emailPattern.test(masterEmail) || !passwordValid(masterPassword)) {
    throw new Error("Invalid master account configuration.");
  }
  if (!db.prepare("SELECT 1 FROM admin_accounts WHERE role = 'super_admin'").get()) {
    insertAccount.run(randomUUID(), masterEmail, "Rawaana Super Admin", "super_admin", await passwordHash(masterPassword));
  }
}

function bearer(req) {
  return /^Bearer ([a-f0-9]{64})$/.exec(req.headers.authorization ?? "")?.[1];
}
function session(token) {
  if (!token) return undefined;
  return db.prepare(`SELECT a.*, s.expires_at AS expiresAt FROM admin_sessions s
    JOIN admin_accounts a ON a.id = s.account_id WHERE s.token_hash = ? AND s.expires_at > ?`).get(tokenHash(token), Date.now());
}
async function readBody(req, limit = 4096) {
  let size = 0;
  const chunks = [];
  for await (const chunk of req) {
    size += chunk.length;
    if (size > limit) throw new Error("body_too_large");
    chunks.push(chunk);
  }
  const body = JSON.parse(Buffer.concat(chunks).toString("utf8"));
  if (!body || typeof body !== "object" || Array.isArray(body)) throw new SyntaxError("Expected a JSON object.");
  return body;
}

const handleHubManagers = createHubManagerHandler({
  db, readBody, adminSession: session, passwordHash, matchesPassword, tokenHash, dummyHash
});
let loginInFlight = 0;
const server = createServer({ requestTimeout: 5000, headersTimeout: 4000 }, async (req, res) => {
  const send = (status, data) => {
    res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
    res.end(JSON.stringify(data));
  };
  try {
    const path = req.url;
    if (req.method === "GET" && path === "/readyz") return send(200, { status: "ok" });
    if (path.startsWith("/api/v1/hub/") || path.startsWith("/api/v1/admin/hub-managers")) {
      return await handleHubManagers(req, send, bearer(req), path);
    }
    if (req.method === "POST" && path === "/api/v1/admin/login") {
      if (loginInFlight >= 8) return send(503, { error: "identity_busy" });
      loginInFlight++;
      try {
        const { email, password } = await readBody(req);
        if (typeof password !== "string" || password.length > 128) return send(401, { error: "invalid_credentials" });
        const account = getAccount.get(normalizeEmail(email));
        if (!await matchesPassword(password, account?.password_hash ?? dummyHash) ||
            !account || getAccountById.get(account.id)?.password_hash !== account.password_hash) {
          return send(401, { error: "invalid_credentials" });
        }
        const token = randomBytes(32).toString("hex");
        const expiresAt = Date.now() + 8 * 3600000;
        db.prepare("DELETE FROM admin_sessions WHERE expires_at <= ?").run(Date.now());
        db.prepare("INSERT INTO admin_sessions VALUES (?, ?, ?)").run(tokenHash(token), account.id, expiresAt);
        return send(200, { token, expiresAt, account: publicAccount(account) });
      } finally {
        loginInFlight--;
      }
    }
    const token = bearer(req);
    const account = session(token);
    if (!account) return send(401, { error: "authentication_required" });

    if (req.method === "GET" && path === "/api/v1/admin/session") return send(200, { account: publicAccount(account), expiresAt: account.expiresAt });
    if (req.method === "PUT" && path === "/api/v1/admin/profile") {
      const data = await readBody(req);
      const name = typeof data.name === "string" ? data.name.trim() : "";
      const email = normalizeEmail(data.email);
      const phone = typeof data.phone === "string" ? data.phone.trim() : "";
      const jobTitle = typeof data.jobTitle === "string" ? data.jobTitle.trim() : "";
      if (!name || name.length > 100 || email.length > 254 || !emailPattern.test(email) ||
          jobTitle.length > 100 || !/^[+0-9(). -]{0,32}$/.test(phone)) {
        return send(400, { error: "invalid_profile" });
      }
      if (email !== account.email && !await matchesPassword(data.currentPassword, account.password_hash)) {
        return send(403, { error: "incorrect_password" });
      }
      const current = session(token);
      if (!current) return send(401, { error: "authentication_required" });
      if (current.email !== account.email || current.password_hash !== account.password_hash) {
        return send(409, { error: "profile_changed" });
      }
      const owner = getAccount.get(email);
      if (owner && owner.id !== current.id) return send(409, { error: "account_exists" });
      db.prepare("UPDATE admin_accounts SET name = ?, email = ?, phone = ?, job_title = ? WHERE id = ?")
        .run(name, email, phone, jobTitle, current.id);
      return send(200, { account: publicAccount(getAccountById.get(current.id)), expiresAt: current.expiresAt });
    }
    if (req.method === "POST" && path === "/api/v1/admin/password") {
      const { currentPassword, newPassword } = await readBody(req);
      if (!passwordValid(newPassword) || currentPassword === newPassword) {
        return send(400, { error: "invalid_new_password" });
      }
      if (!await matchesPassword(currentPassword, account.password_hash)) {
        return send(403, { error: "incorrect_password" });
      }
      const nextHash = await passwordHash(newPassword);
      const current = session(token);
      if (!current || current.password_hash !== account.password_hash) {
        return send(401, { error: "authentication_required" });
      }
      db.exec("BEGIN");
      try {
        db.prepare("UPDATE admin_accounts SET password_hash = ? WHERE id = ?").run(nextHash, current.id);
        db.prepare("DELETE FROM admin_sessions WHERE account_id = ?").run(current.id);
        db.exec("COMMIT");
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
      return send(200, { status: "password_changed" });
    }
    if (req.method === "POST" && path === "/api/v1/admin/revoke-other-sessions") {
      db.prepare("DELETE FROM admin_sessions WHERE account_id = ? AND token_hash <> ?").run(account.id, tokenHash(token));
      return send(200, { status: "other_sessions_revoked" });
    }
    if (req.method === "POST" && path === "/api/v1/admin/logout") {
      db.prepare("DELETE FROM admin_sessions WHERE token_hash = ?").run(tokenHash(token));
      return send(200, { status: "signed_out" });
    }
    if (req.method === "GET" && path === "/api/v1/admin/accounts") {
      if (account.role !== "super_admin") return send(403, { error: "forbidden" });
      const accounts = db.prepare("SELECT id, name, email, role FROM admin_accounts ORDER BY email LIMIT 200").all();
      return send(200, { accounts });
    }
    if (req.method === "POST" && path === "/api/v1/admin/accounts") {
      if (account.role !== "super_admin") return send(403, { error: "forbidden" });
      const data = await readBody(req);
      const name = typeof data.name === "string" ? data.name.trim() : "";
      const email = normalizeEmail(data.email);
      if (!name || name.length > 100 || email.length > 254 || !emailPattern.test(email) ||
          !passwordValid(data.password) || !["admin", "staff"].includes(data.role)) {
        return send(400, { error: "invalid_account" });
      }
      const newAccount = { id: randomUUID(), name, email, role: data.role };
      const created = insertAccount.run(newAccount.id, email, name, data.role, await passwordHash(data.password));
      if (!created.changes) return send(409, { error: "account_exists" });
      return send(201, { account: newAccount });
    }
    return send(404, { error: "not_found" });
  } catch (error) {
    if (error.message === "body_too_large") return send(413, { error: "body_too_large" });
    if (error instanceof SyntaxError) return send(400, { error: "invalid_request" });
    if (error.message === "operations_unavailable") return send(503, { error: "operations_unavailable" });
    console.error(JSON.stringify({ service: "identity", event: "request_failed", code: error.code ?? error.name }));
    return send(500, { error: "identity_error" });
  }
});
server.listen(Number(process.env.IDENTITY_PORT ?? 4302), process.env.IDENTITY_HOST ?? "127.0.0.1");
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => server.close(() => db.close()));
