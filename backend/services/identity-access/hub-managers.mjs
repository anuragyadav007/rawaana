import { randomBytes, randomUUID } from "node:crypto";
import { createHubKyc } from "./hub-kyc.mjs";

const role = "hub_manager";
const usernamePattern = /^[a-z0-9][a-z0-9._-]{2,63}$/;
const hubIdPattern = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
const statuses = ["active", "deactivated", "terminated"];
const text = (value, max) => typeof value === "string" && value.trim().length <= max ? value.trim() : "";
const passwordValid = value => typeof value === "string" && value.length >= 8 && value.length <= 128;
const usernameFrom = value => text(value, 64).toLowerCase();

export function createHubManagerHandler({ db, readBody, adminSession, passwordHash, matchesPassword, tokenHash, dummyHash }) {
  db.exec(`
    CREATE TABLE IF NOT EXISTS hub_managers (
      id TEXT PRIMARY KEY, username TEXT NOT NULL UNIQUE, name TEXT NOT NULL,
      email TEXT NOT NULL, phone TEXT NOT NULL, job_title TEXT NOT NULL,
      country TEXT NOT NULL, region TEXT NOT NULL, city_id TEXT NOT NULL, city_name TEXT NOT NULL,
      hub_id TEXT NOT NULL, hub_name TEXT NOT NULL, password_hash TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('active', 'deactivated', 'terminated')),
      must_change_password INTEGER NOT NULL DEFAULT 1, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
      last_login_at INTEGER, sign_in_count INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE IF NOT EXISTS hub_manager_sessions (
      token_hash TEXT PRIMARY KEY, account_id TEXT NOT NULL REFERENCES hub_managers(id), expires_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS hub_manager_session_account ON hub_manager_sessions(account_id, expires_at);
    CREATE TABLE IF NOT EXISTS hub_manager_activity (
      id INTEGER PRIMARY KEY, account_id TEXT NOT NULL REFERENCES hub_managers(id),
      actor_id TEXT NOT NULL, action TEXT NOT NULL, occurred_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS hub_manager_activity_account ON hub_manager_activity(account_id, id);
  `);
  const byId = db.prepare("SELECT * FROM hub_managers WHERE id = ?");
  const byUsername = db.prepare("SELECT * FROM hub_managers WHERE username = ?");
  const deleteSessions = db.prepare("DELETE FROM hub_manager_sessions WHERE account_id = ?");
  const sessionByToken = db.prepare(`SELECT a.*, s.expires_at AS expiresAt FROM hub_manager_sessions s
    JOIN hub_managers a ON a.id=s.account_id WHERE s.token_hash=? AND s.expires_at>? AND a.status='active'`);
  const recordEvent = db.prepare("INSERT INTO hub_manager_activity (account_id, actor_id, action, occurred_at) VALUES (?, ?, ?, ?)");
  const event = (id, actor, action) => recordEvent.run(id, actor, action, Date.now());
  const publicAccount = row => ({
    id: row.id, role, username: row.username, name: row.name, email: row.email, phone: row.phone, jobTitle: row.job_title,
    status: row.status, mustChangePassword: Boolean(row.must_change_password),
    assignment: { country: row.country, region: row.region, cityId: row.city_id, city: row.city_name, hubId: row.hub_id, hubName: row.hub_name }
  });
  const adminProfile = row => ({
    ...publicAccount(row), createdAt: row.created_at, updatedAt: row.updated_at, lastLoginAt: row.last_login_at,
    analytics: {
      signIns: row.sign_in_count,
      activeSessions: db.prepare("SELECT COUNT(*) AS count FROM hub_manager_sessions WHERE account_id=? AND expires_at>?").get(row.id, Date.now()).count
    }
  });
  function transaction(work) {
    db.exec("BEGIN IMMEDIATE");
    try {
      const result = work();
      db.exec("COMMIT");
      return result;
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
  }
  async function assignedHub(hubId) {
    const origin = process.env.OPERATIONS_ORIGIN;
    if (!origin) throw new Error("operations_unavailable");
    try {
      const response = await fetch(new URL("/api/v1/hubs/" + hubId, origin), {
        signal: AbortSignal.timeout(1500), redirect: "error"
      });
      if (response.status === 404) return null;
      if (!response.ok) throw new Error("hub_lookup_failed");
      return (await response.json()).hub;
    } catch {
      throw new Error("operations_unavailable");
    }
  }

  const activeManager = token => token && sessionByToken.get(tokenHash(token), Date.now());
  const kyc = createHubKyc({ db, readBody, transaction, event, adminSession, activeManager });
  let signInsInFlight = 0;
  return async function handleHubManagers(req, send, token, path) {
    if (path.startsWith("/api/v1/admin/hub-managers")) {
      const admin = adminSession(token);
      if (!admin) return send(401, { error: "authentication_required" });
      if (admin.role !== "super_admin") return send(403, { error: "forbidden" });
      const kycPath = /^\/api\/v1\/admin\/hub-managers\/([a-f0-9-]{36})\/kyc(?:\/(document|selfie|review))?$/.exec(path);
      if (kycPath) {
        if (!byId.get(kycPath[1])) return send(404, { error: "not_found" });
        return await kyc.admin(req, send, token, admin, kycPath[1], kycPath[2]);
      }
      const id = /^\/api\/v1\/admin\/hub-managers\/([a-f0-9-]{36})(?:\/(status|password))?$/.exec(path);
      if (path === "/api/v1/admin/hub-managers") {
        if (req.method === "GET") {
          const accounts = db.prepare(`SELECT id, username, name, country, region, city_name AS city, hub_name AS hubName,
            status, last_login_at AS lastLoginAt FROM hub_managers ORDER BY name, id`).all();
          return send(200, { accounts });
        }
        if (req.method === "POST") {
          const body = await readBody(req);
          const name = text(body.name, 100), username = usernameFrom(body.username), email = text(body.email, 254).toLowerCase();
          const phone = text(body.phone, 32), jobTitle = text(body.jobTitle, 100) || "Hub manager", hubId = text(body.hubId, 64);
          if (!name || !usernamePattern.test(username) || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ||
              !/^[+0-9(). -]{0,32}$/.test(phone) || !hubIdPattern.test(hubId) || !passwordValid(body.password)) {
            return send(400, { error: "invalid_hub_manager" });
          }
          const hub = await assignedHub(hubId);
          if (!hub || hub.country !== body.country || hub.region !== body.region || hub.cityId !== body.cityId) {
            return send(400, { error: "invalid_hub_assignment" });
          }
          const hash = await passwordHash(body.password);
          if (!adminSession(token)) return send(401, { error: "authentication_required" });
          const accountId = randomUUID(), now = Date.now();
          const created = transaction(() => {
            const result = db.prepare(`INSERT INTO hub_managers
              (id, username, name, email, phone, job_title, country, region, city_id, city_name, hub_id, hub_name, password_hash, status, created_at, updated_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?) ON CONFLICT(username) DO NOTHING`)
              .run(accountId, username, name, email, phone, jobTitle, hub.country, hub.region, hub.cityId, hub.city, hub.id, hub.name, hash, now, now);
            if (!result.changes) return false;
            event(accountId, admin.id, "created");
            return true;
          });
          return created ? send(201, { account: adminProfile(byId.get(accountId)) }) : send(409, { error: "username_exists" });
        }
      }
      const row = id && byId.get(id[1]);
      if (!row) return send(404, { error: "not_found" });
      if (!id[2] && req.method === "GET") {
        const activity = db.prepare(`SELECT a.action, a.occurred_at AS occurredAt, COALESCE(s.name, ?) AS actor
          FROM hub_manager_activity a LEFT JOIN admin_accounts s ON a.actor_id=s.id
          WHERE a.account_id=? ORDER BY a.id DESC LIMIT 50`).all(row.name, row.id);
        return send(200, { account: adminProfile(row), activity });
      }
      if (id[2] === "status" && req.method === "PUT") {
        const { status } = await readBody(req);
        if (!statuses.includes(status)) return send(400, { error: "invalid_account_status" });
        if (status === "active" && row.status !== "active") {
          const hub = await assignedHub(row.hub_id);
          if (!hub || hub.cityId !== row.city_id || hub.country !== row.country || hub.region !== row.region) {
            return send(400, { error: "invalid_hub_assignment" });
          }
        }
        if (!adminSession(token)) return send(401, { error: "authentication_required" });
        if (byId.get(row.id).status !== row.status) return send(409, { error: "account_changed" });
        if (status !== row.status) transaction(() => {
          db.prepare("UPDATE hub_managers SET status=?, updated_at=? WHERE id=?").run(status, Date.now(), row.id);
          deleteSessions.run(row.id);
          event(row.id, admin.id, status === "active" ? "reactivated" : status);
        });
        return send(200, { account: adminProfile(byId.get(row.id)) });
      }
      if (id[2] === "password" && req.method === "POST") {
        const { newPassword } = await readBody(req);
        if (!passwordValid(newPassword)) return send(400, { error: "invalid_hub_password" });
        const hash = await passwordHash(newPassword);
        if (!adminSession(token)) return send(401, { error: "authentication_required" });
        if (byId.get(row.id).password_hash !== row.password_hash) return send(409, { error: "account_changed" });
        transaction(() => {
          db.prepare("UPDATE hub_managers SET password_hash=?, must_change_password=1, updated_at=? WHERE id=?").run(hash, Date.now(), row.id);
          deleteSessions.run(row.id);
          event(row.id, admin.id, "password_reset");
        });
        return send(200, { status: "password_reset" });
      }
      return send(404, { error: "not_found" });
    }

    if (path === "/api/v1/hub/login" && req.method === "POST") {
      if (signInsInFlight >= 8) return send(503, { error: "identity_busy" });
      signInsInFlight++;
      try {
        const { username, password } = await readBody(req);
        const row = byUsername.get(usernameFrom(username));
        const valid = await matchesPassword(password, row?.password_hash ?? dummyHash);
        const current = row && byId.get(row.id);
        if (!valid || current?.status !== "active" || current.password_hash !== row.password_hash) {
          return send(401, { error: "invalid_credentials" });
        }
        const secret = randomBytes(32).toString("hex"), now = Date.now(), expiresAt = now + 8 * 3600000;
        transaction(() => {
          db.prepare("DELETE FROM hub_manager_sessions WHERE expires_at<=?").run(now);
          db.prepare("INSERT INTO hub_manager_sessions VALUES (?, ?, ?)").run(tokenHash(secret), current.id, expiresAt);
          db.prepare("UPDATE hub_managers SET last_login_at=?, sign_in_count=sign_in_count+1 WHERE id=?").run(now, current.id);
          event(current.id, current.id, "signed_in");
        });
        return send(200, { token: secret, expiresAt, account: publicAccount(current) });
      } finally {
        signInsInFlight--;
      }
    }
    const session = activeManager(token);
    if (!session) return send(401, { error: "authentication_required" });
    if (path === "/api/v1/hub/kyc") return await kyc.manager(req, send, token, session);
    if (path === "/api/v1/hub/session" && req.method === "GET") {
      return send(200, { account: publicAccount(session), expiresAt: session.expiresAt });
    }
    if (path === "/api/v1/hub/dashboard" && req.method === "GET") {
      if (session.must_change_password) return send(403, { error: "password_change_required" });
      const hub = await assignedHub(session.hub_id);
      const current = sessionByToken.get(tokenHash(token), Date.now());
      if (!current) return send(401, { error: "authentication_required" });
      const assignmentAvailable = hub && hub.cityId === current.city_id && hub.country === current.country && hub.region === current.region;
      const activity = db.prepare(`SELECT action, occurred_at AS occurredAt FROM hub_manager_activity
        WHERE account_id=? ORDER BY id DESC LIMIT 30`).all(current.id);
      return send(200, {
        account: publicAccount(current),
        hub: assignmentAvailable ? {
          id: hub.id, name: hub.name, status: hub.status, address: hub.address, hours: hub.hours,
          postalCode: hub.postalCode, latitude: hub.latitude, longitude: hub.longitude
        } : null,
        analytics: { signIns: current.sign_in_count, lastSignInAt: current.last_login_at },
        activity
      });
    }
    if (path === "/api/v1/hub/logout" && req.method === "POST") {
      db.prepare("DELETE FROM hub_manager_sessions WHERE token_hash=?").run(tokenHash(token));
      return send(200, { status: "signed_out" });
    }
    if (path === "/api/v1/hub/password" && req.method === "POST") {
      const { currentPassword, newPassword } = await readBody(req);
      if (!passwordValid(newPassword)) return send(400, { error: "invalid_hub_password" });
      if (!await matchesPassword(currentPassword, session.password_hash)) return send(403, { error: "incorrect_password" });
      if (currentPassword === newPassword) return send(400, { error: "hub_password_unchanged" });
      const hash = await passwordHash(newPassword);
      const current = sessionByToken.get(tokenHash(token), Date.now());
      if (!current || current.password_hash !== session.password_hash) return send(401, { error: "authentication_required" });
      transaction(() => {
        db.prepare("UPDATE hub_managers SET password_hash=?, must_change_password=0, updated_at=? WHERE id=?").run(hash, Date.now(), current.id);
        deleteSessions.run(current.id);
        event(current.id, current.id, "password_changed");
      });
      return send(200, { status: "password_changed" });
    }
    return send(404, { error: "not_found" });
  };
}
