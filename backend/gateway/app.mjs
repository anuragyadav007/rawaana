import Fastify from "fastify";
import { randomUUID } from "node:crypto";
import { apiRoutes } from "./policies.mjs";

export function origin(value) {
  const url = new URL(value);
  if (!["http:", "https:"].includes(url.protocol) || url.href !== url.origin + "/") {
    throw new Error("Expected a bare HTTP or HTTPS origin.");
  }
  return url.origin;
}

export function limitSetting(value, defaultValue, name) {
  const number = Number(value ?? defaultValue);
  if (!Number.isSafeInteger(number) || number < 1) throw new Error(name + " must be a positive integer.");
  return number;
}

async function readJson(response, maxBytes) {
  const contentType = response.headers.get("content-type") ?? "";
  if (!response.body || !/^application\/json(?:\s*;|$)/i.test(contentType)) {
    await response.body?.cancel();
    throw new Error("Invalid upstream content type");
  }
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > maxBytes) throw new Error("Upstream response exceeds limit");
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks, size).toString("utf8"));
}

export function createGateway({ operations, identity, limiter, browserOrigins = [], trustProxy = false,
  maxInFlight = 128, requestsPerWindow = 120, windowMs = 60000, upstreamTimeoutMs = 2000, readinessTimeoutMs = 1000, maxResponseBytes = 1048576, signInLimit = 8, logger = true }) {
  const app = Fastify({
    logger, trustProxy, requestIdHeader: false, genReqId: () => randomUUID(),
    logController: new Fastify.LogController({ disableRequestLogging: true }), connectionTimeout: 10000, requestTimeout: 10000,
    bodyLimit: 4096, routerOptions: { ignoreTrailingSlash: true, maxParamLength: 100 }
  });
  let inFlight = 0;
  let draining = false;
  app.server.headersTimeout = 5000;
  app.addHook("onRequest", async (req, reply) => {
    reply.headers({ "X-Request-Id": req.id, "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" });
    const target = req.raw.url;
    if (!target?.startsWith("/") || target.startsWith("//") || target.includes("\\")) {
      return reply.code(400).send({ error: "invalid_request_target" });
    }
    if (target.length > 2048) return reply.code(414).send({ error: "request_target_too_long" });
  });
  app.addHook("onResponse", async (req, reply) => {
    req.log.info({ route: req.routeOptions.url ?? "unmatched", status: reply.statusCode,
      durationMs: Math.round(reply.elapsedTime) }, "request completed");
  });
  app.setErrorHandler((error, req, reply) => {
    const status = error.statusCode >= 400 && error.statusCode < 500 ? error.statusCode : 500;
    if (status === 500) req.log.error({ code: error.code ?? "internal_error" }, "gateway request failed");
    return reply.code(status).send({ error: status === 500 ? "internal_error" : "invalid_request" });
  });
  const upstreams = { operations, identity };
  const routesByPath = new Map();
  for (const policy of apiRoutes) {
    const methods = routesByPath.get(policy.path) ?? [];
    methods.push(policy.method);
    if (policy.method === "GET") methods.push("HEAD");
    routesByPath.set(policy.path, methods);
  }

  function cors(req, reply) {
    if (!browserOrigins.length) return;
    reply.header("Vary", "Origin");
    if (browserOrigins.includes(req.headers.origin)) {
      reply.headers({ "Access-Control-Allow-Origin": req.headers.origin, "Access-Control-Expose-Headers":
        "X-Request-Id, Retry-After, RateLimit-Limit, RateLimit-Remaining, RateLimit-Reset" });
    }
  }
  app.setNotFoundHandler((req, reply) => {
    const path = req.raw.url.split("?", 1)[0].replace(/\/$/, "");
    const registered = routesByPath.get(path) ?? (/^\/api\/v1\/hubs\/[a-z0-9-]+$/.test(path) ? routesByPath.get("/api/v1/hubs/:id") : undefined);
    if (registered) {
      cors(req, reply);
      return reply.header("Allow", [...registered, "OPTIONS"].join(", ")).code(405).send({ error: "method_not_allowed" });
    }
    return reply.code(404).send({ error: "not_found" });
  });

  const fetchUpstream = (base, path, options) => fetch(new URL(path, base), { ...options, redirect: "error" });
  app.get("/healthz", async () => ({ status: "ok", service: "gateway" }));
  app.get("/readyz", async (req, reply) => {
    if (draining || !(await limiter.ready())) return reply.code(503).send({ error: "gateway_not_ready" });
    for (const [service, upstream] of Object.entries(upstreams)) {
      if (!upstream) continue;
      try {
        const response = await fetchUpstream(upstream, "/readyz", { signal: AbortSignal.timeout(readinessTimeoutMs) });
        await response.body?.cancel();
        if (response.ok) continue;
      } catch {
        // Return the dependency name without exposing the private address.
      }
      return reply.code(503).send({ error: service + "_unavailable" });
    }
    return { status: "ok", service: "gateway" };
  });

  async function authorize(req, reply, policy, signal) {
    if (!/^Bearer [a-f0-9]{64}$/.test(req.headers.authorization ?? "")) {
      reply.header("WWW-Authenticate", "Bearer").code(401).send({ error: "authentication_required" });
      return false;
    }
    let account;
    try {
      const response = await fetchUpstream(identity, policy.sessionPath ?? "/api/v1/admin/session", {
        headers: { Authorization: req.headers.authorization, Accept: "application/json", "X-Request-Id": req.id }, signal
      });
      if (!response.ok) {
        await response.body?.cancel();
        if (response.status === 401) {
          reply.header("WWW-Authenticate", "Bearer").code(401).send({ error: "authentication_required" });
          return false;
        }
      } else {
        ({ account } = await readJson(response, 8192));
      }
    } catch {
      // An unavailable authority cannot authorize a request.
    }
    if (typeof account?.id !== "string" || typeof account.role !== "string") {
      reply.code(503).send({ error: "identity_unavailable" });
      return false;
    }
    if (!policy.roles.includes(account.role)) {
      reply.code(403).send({ error: "forbidden" });
      return false;
    }
    return true;
  }

  const quotas = { public: requestsPerWindow, "network-watch": requestsPerWindow, admin: requestsPerWindow, "sign-in": signInLimit,
    credentials: signInLimit, tracking: signInLimit, intake: signInLimit };
  for (const policy of apiRoutes) {
    app.route({ method: policy.method, url: policy.path, bodyLimit: policy.bodyLimit, async handler(req, reply) {
      cors(req, reply);
      if (req.params.id && !/^[a-z0-9-]+$/.test(req.params.id)) return reply.code(404).send({ error: "not_found" });
      if (draining || inFlight >= maxInFlight) {
        return reply.header("Retry-After", "1").code(503).send({ error: "gateway_busy" });
      }

      inFlight++;
      const disconnect = new AbortController();
      const abort = () => disconnect.abort();
      reply.raw.once("close", abort);
      try {
        const quota = quotas[policy.quota];
        let rate;
        try {
          rate = await limiter.take(policy.quota + ":" + req.ip, windowMs);
        } catch {
          req.log.warn("rate limit store unavailable");
          return reply.header("Retry-After", "1").code(503).send({ error: "rate_limit_unavailable" });
        }
        const loginName = policy.path === "/api/v1/hub/login" ? req.body?.username : req.body?.email;
        if (policy.quota === "sign-in" && rate.count <= quota && typeof loginName === "string" && loginName.length <= 254) {
          const normalizedLoginName = loginName.trim().toLowerCase();
          if (normalizedLoginName) {
            try {
              const accountRate = await limiter.take("sign-in-account:" + normalizedLoginName, windowMs);
              if (accountRate.count > rate.count) rate = accountRate;
            } catch {
              return reply.header("Retry-After", "1").code(503).send({ error: "rate_limit_unavailable" });
            }
          }
        }
        if (disconnect.signal.aborted) return;
        reply.headers({ "RateLimit-Limit": quota, "RateLimit-Remaining": Math.max(0, quota - rate.count),
          "RateLimit-Reset": rate.retryAfter });
        if (rate.count > quota) return reply.header("Retry-After", rate.retryAfter).code(429).send({ error: "rate_limit_exceeded" });
        const upstream = upstreams[policy.upstream];
        if (!upstream) return reply.code(503).send({ error: "service_unavailable" });

        if (policy.access === "admin") {
          const checkSignal = AbortSignal.any([disconnect.signal, AbortSignal.timeout(upstreamTimeoutMs)]);
          if (!await authorize(req, reply, policy, checkSignal)) return;
        }

        const headers = { Accept: "application/json", "X-Request-Id": req.id };
        if (policy.access === "admin") headers.Authorization = req.headers.authorization;
        if (req.body !== undefined) headers["Content-Type"] = "application/json";
        const search = new URL("http://gateway.local" + req.raw.url).search;
        const timeout = AbortSignal.timeout(["sign-in", "credentials"].includes(policy.quota) ? Math.max(5000, upstreamTimeoutMs) : upstreamTimeoutMs);
        const path = policy.path.replace(":id", () => req.params.id) + search;
        try {
          const response = await fetchUpstream(upstream, path, {
            method: policy.method, headers, body: req.body === undefined ? undefined : JSON.stringify(req.body),
            signal: AbortSignal.any([timeout, disconnect.signal])
          });
          if (![200, 201, 400, 401, 403, 404, 409, 413, 429, 503].includes(response.status)) {
            await response.body?.cancel();
            return reply.code(502).send({ error: "invalid_upstream_response" });
          }
          return reply.code(response.status).send(await readJson(response, maxResponseBytes));
        } catch {
          if (disconnect.signal.aborted) return;
          return reply.code(timeout.aborted ? 504 : 502).send({ error: "upstream_unavailable" });
        }
      } finally {
        reply.raw.removeListener("close", abort);
        inFlight--;
      }
    } });
  }
  for (const [path, methods] of routesByPath) {
    app.options(path, async (req, reply) => {
      cors(req, reply);
      return reply.header("Access-Control-Allow-Methods", [...methods, "OPTIONS"].join(", "))
        .header("Access-Control-Allow-Headers", "Authorization, Content-Type").code(204).send();
    });
  }

  return { app, drain: () => { draining = true; } };
}
