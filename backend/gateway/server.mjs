import { createGateway, limitSetting, origin } from "./app.mjs";
import { createLimiter } from "./limiter.mjs";

const list = value => (value ?? "").split(",").map(item => item.trim()).filter(Boolean);
const host = process.env.GATEWAY_HOST ?? "127.0.0.1";
const rateStore = process.env.GATEWAY_RATE_STORE ?? "redis";
const namespace = process.env.GATEWAY_RATE_NAMESPACE ?? "rawaana:gateway:v1";
if (!["redis", "sqlite"].includes(rateStore)) throw new Error("Unknown GATEWAY_RATE_STORE.");
if (rateStore === "sqlite" && (process.env.NODE_ENV === "production" || !["127.0.0.1", "::1"].includes(host))) {
  throw new Error("The SQLite rate store is for loopback development only.");
}
const limiter = rateStore === "sqlite"
  ? (await import("./offline-limiter.mjs")).createOfflineLimiter(process.env.GATEWAY_RATE_SQLITE_PATH ?? ".local-data/gateway-rate.sqlite", namespace)
  : createLimiter(process.env.REDIS_URL ?? "redis://127.0.0.1:6379", namespace);
const trustedProxies = list(process.env.GATEWAY_TRUSTED_PROXIES);
const { app, drain } = createGateway({
  identity: process.env.IDENTITY_ORIGIN ? origin(process.env.IDENTITY_ORIGIN) : undefined,
  operations: origin(process.env.OPERATIONS_ORIGIN ?? "http://127.0.0.1:4301"),
  limiter,
  browserOrigins: list(process.env.GATEWAY_BROWSER_ORIGINS).map(origin),
  trustProxy: trustedProxies.length ? trustedProxies : false,
  signInLimit: limitSetting(process.env.GATEWAY_SIGN_IN_LIMIT, 8, "GATEWAY_SIGN_IN_LIMIT"),
  requestsPerWindow: limitSetting(process.env.GATEWAY_RATE_LIMIT, 120, "GATEWAY_RATE_LIMIT"),
  windowMs: limitSetting(process.env.GATEWAY_RATE_WINDOW_MS, 60000, "GATEWAY_RATE_WINDOW_MS"),
  maxInFlight: limitSetting(process.env.GATEWAY_MAX_IN_FLIGHT, 128, "GATEWAY_MAX_IN_FLIGHT"),
  upstreamTimeoutMs: limitSetting(process.env.GATEWAY_UPSTREAM_TIMEOUT_MS, 2000, "GATEWAY_UPSTREAM_TIMEOUT_MS"),
  readinessTimeoutMs: limitSetting(process.env.GATEWAY_READINESS_TIMEOUT_MS, 1000, "GATEWAY_READINESS_TIMEOUT_MS"),
  maxResponseBytes: limitSetting(process.env.GATEWAY_MAX_RESPONSE_BYTES, 1048576, "GATEWAY_MAX_RESPONSE_BYTES")
});

if (limiter.client) {
  limiter.client.on("error", error => app.log.warn({ code: error.code ?? error.name }, "Redis connection error"));
  limiter.client.connect().catch(() => app.log.error("Redis connection closed"));
}
app.addHook("onClose", async () => {
  if (limiter.client?.isOpen) limiter.client.destroy();
  limiter.close?.();
});
try {
  await app.listen({ port: Number(process.env.GATEWAY_PORT ?? 4300), host });
} catch (error) {
  await app.close();
  throw error;
}

let stopping = false;
async function stop() {
  if (stopping) return;
  stopping = true;
  drain();
  const timer = setTimeout(() => process.exit(1), 10000);
  timer.unref();
  try {
    await app.close();
  } finally {
    clearTimeout(timer);
  }
}
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => void stop().catch(() => { process.exitCode = 1; }));
