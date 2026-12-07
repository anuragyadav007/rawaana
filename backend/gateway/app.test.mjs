import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { createGateway } from "./app.mjs";

test("gateway replicas share limits, preserve hub responses and fail closed", async t => {
  let upstreamRequests = 0;
  const upstream = createServer((req, res) => {
    upstreamRequests++;
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ path: req.url, requestId: req.headers["x-request-id"] }));
  });
  await new Promise(resolve => upstream.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => upstream.close(resolve)));

  const counters = new Map();
  let available = true;
  const limiter = {
    ready: async () => available,
    async take(ip) {
      if (!available) throw new Error("store offline");
      const count = (counters.get(ip) ?? 0) + 1;
      counters.set(ip, count);
      return { count, retryAfter: 30 };
    }
  };
  const config = {
    operations: "http://127.0.0.1:" + upstream.address().port,
    limiter, logger: false, requestsPerWindow: 2, trustProxy: ["127.0.0.1"],
    browserOrigins: ["https://rawaana.example"]
  };
  const first = createGateway(config);
  const second = createGateway(config);
  t.after(() => Promise.all([first.app.close(), second.app.close()]));
  const headers = { "x-forwarded-for": "192.0.2.1", origin: "https://rawaana.example", "x-request-id": "client-supplied" };
  const call = (gateway, url, headersOverride = headers) => gateway.app.inject({ method: "GET", url, headers: headersOverride });
  const response = await call(first, "/api/v1/hubs?limit=5");
  assert.equal(response.statusCode, 200);
  assert.equal(response.json().path, "/api/v1/hubs?limit=5");
  assert.equal(response.json().requestId, response.headers["x-request-id"]);
  assert.notEqual(response.headers["x-request-id"], "client-supplied");
  assert.equal(response.headers["access-control-allow-origin"], "https://rawaana.example");
  assert.equal((await call(second, "/api/v1/hubs/delhi")).statusCode, 200);
  const rejected = await call(first, "/api/v1/hubs");
  assert.equal(rejected.statusCode, 429);
  assert.equal(rejected.headers["retry-after"], "30");
  assert.equal(upstreamRequests, 2);

  const other = await call(first, "/api/v1/hubs", { "x-forwarded-for": "192.0.2.2", origin: "https://other.example" });
  assert.equal(other.statusCode, 200);
  assert.equal(other.headers["access-control-allow-origin"], undefined);
  assert.equal((await first.app.inject({ method: "POST", url: "/api/v1/hubs" })).statusCode, 405);
  assert.equal((await call(first, "/api/v1/bookings")).statusCode, 404);

  available = false;
  assert.equal((await call(first, "/api/v1/hubs")).statusCode, 503);
  assert.equal((await call(first, "/readyz")).statusCode, 503);
  assert.equal((await call(first, "/healthz")).statusCode, 200);
  available = true;
  assert.equal((await call(second, "/readyz")).statusCode, 200);
  second.drain();
  assert.equal((await call(second, "/readyz")).statusCode, 503);
});

test("forwarded addresses from an untrusted peer cannot reset a client's quota", async t => {
  const identities = [];
  const gateway = createGateway({
    operations: "http://127.0.0.1:1", logger: false, requestsPerWindow: 1,
    limiter: { take: async ip => ({ count: identities.push(ip) + 1, retryAfter: 60 }) }
  });
  t.after(() => gateway.app.close());
  for (const ip of ["192.0.2.10", "192.0.2.20"]) {
    const response = await gateway.app.inject({ url: "/api/v1/hubs", headers: { "x-forwarded-for": ip } });
    assert.equal(response.statusCode, 429);
  }
  assert.equal(identities.length, 2);
  assert.equal(identities[0], identities[1]);
});
test("gateway denies unauthenticated and unauthorized admin requests before Operations", async t => {
  let reachedOperations = 0;
  const sessions = {
    ["a".repeat(64)]: { id: "staff-1", role: "staff" },
    ["b".repeat(64)]: { id: "admin-1", role: "admin" },
    ["c".repeat(64)]: { id: "master-1", role: "super_admin" }
  };
  const stub = createServer((req, res) => {
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/api/v1/admin/session") {
      const token = req.headers.authorization?.slice(7);
      if (token === "f".repeat(64)) {
        res.writeHead(503).end(JSON.stringify({ error: "storage_unavailable" }));
        return;
      }
      const account = sessions[token];
      res.writeHead(account ? 200 : 401).end(JSON.stringify(account ? { account } : { error: "invalid_session" }));
      return;
    }
    if (req.url === "/api/v1/admin/cities") reachedOperations++;
    assert.equal(req.headers["x-role"], undefined);
    res.end(JSON.stringify({ status: "ok" }));
  });
  await new Promise(resolve => stub.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => stub.close(resolve)));

  const origin = "http://127.0.0.1:" + stub.address().port;
  const counts = new Map();
  const { app } = createGateway({ operations: origin, identity: origin, logger: false, limiter: {
    ready: async () => true,
    async take(key) {
      const count = (counts.get(key) ?? 0) + 1;
      counts.set(key, count);
      return { count, retryAfter: 19 };
    }
  }, signInLimit: 1 });
  t.after(() => app.close());

  const call = (method, path, char) => app.inject({ method, url: "/api/v1/" + path,
    headers: { ...(char ? { Authorization: "Bearer " + char.repeat(64) } : {}), "X-Role": "super_admin" } });
  const missing = await call("PUT", "admin/cities");
  assert.equal(missing.statusCode, 401);
  assert.equal(missing.headers["www-authenticate"], "Bearer");
  assert.equal((await call("PUT", "admin/cities", "d")).statusCode, 401);
  assert.equal((await call("PUT", "admin/cities", "a")).statusCode, 403);
  assert.equal((await call("PUT", "admin/cities", "f")).statusCode, 503);
  assert.equal((await call("GET", "admin/accounts", "b")).statusCode, 403);
  assert.equal(reachedOperations, 0);
  assert.equal((await call("PUT", "admin/cities", "b")).statusCode, 200);
  assert.equal(reachedOperations, 1);
  assert.equal((await call("GET", "admin/accounts", "c")).statusCode, 200);
  assert.equal((await call("PUT", "admin/network-status", "a")).statusCode, 403);
  assert.equal((await call("PUT", "admin/network-status", "b")).statusCode, 403);
  assert.equal((await call("PUT", "admin/network-status", "c")).statusCode, 200);
  assert.equal((await call("GET", "cities")).statusCode, 200);
  assert.equal((await call("POST", "admin/login")).statusCode, 200);
  const limited = await call("POST", "admin/login");
  assert.equal(limited.statusCode, 429);
  assert.equal(limited.headers["retry-after"], "19");
  assert.equal((await call("POST", "tracking/location")).statusCode, 503);
  assert.equal((await call("POST", "franchise/applications")).statusCode, 503);
});
