import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";
import { setTimeout as delay } from "node:timers/promises";

const root = fileURLToPath(new URL("../", import.meta.url));
process.chdir(root);
const config = "platform/.env.offline";
process.loadEnvFile(existsSync(config) ? config : config + ".example");
const identityFile = "platform/.local-data/admin-bootstrap.env";
if (!process.env.ADMIN_MASTER_EMAIL && !process.env.ADMIN_MASTER_PASSWORD) {
  mkdirSync("platform/.local-data", { recursive: true });
  try {
    writeFileSync(identityFile, "ADMIN_MASTER_EMAIL=master@rawaana.local\nADMIN_MASTER_PASSWORD=" +
      randomBytes(20).toString("hex") + "\n", { flag: "wx", mode: 0o600 });
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
  process.loadEnvFile(identityFile);
}
const env = { ...process.env, GATEWAY_RATE_STORE: "sqlite", IDENTITY_HOST: "127.0.0.1" };
if (!env.HUB_KYC_ENCRYPTION_KEY) {
  const keyFile = "platform/.local-data/hub-kyc.env";
  mkdirSync("platform/.local-data", { recursive: true });
  try {
    writeFileSync(keyFile, "HUB_KYC_ENCRYPTION_KEY=" + randomBytes(32).toString("hex") + "\n", { flag: "wx", mode: 0o600 });
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  }
  process.loadEnvFile(keyFile);
  env.HUB_KYC_ENCRYPTION_KEY = process.env.HUB_KYC_ENCRYPTION_KEY;
}
env.IDENTITY_PORT ??= "4302";
env.IDENTITY_SQLITE_PATH ??= "platform/.local-data/identity.sqlite";
env.PREVIEW_PORT ??= "4173";
if (env.NODE_ENV === "production") throw new Error("Offline mode requires a development environment.");
if (env.OPERATIONS_HOST !== "127.0.0.1" || env.GATEWAY_HOST !== "127.0.0.1") {
  throw new Error("Offline services must bind to 127.0.0.1.");
}
const operationsUrl = "http://127.0.0.1:" + env.OPERATIONS_PORT;
const gatewayUrl = "http://127.0.0.1:" + env.GATEWAY_PORT;
env.OPERATIONS_ORIGIN = operationsUrl;
env.IDENTITY_ORIGIN = "http://127.0.0.1:" + env.IDENTITY_PORT;
const previewUrl = "http://127.0.0.1:" + env.PREVIEW_PORT;
env.GATEWAY_BROWSER_ORIGINS = [env.GATEWAY_BROWSER_ORIGINS, previewUrl].filter(Boolean).join(",");
env.RAWAANA_API_ORIGIN = "";
const build = spawnSync(process.execPath, ["frontend/rawaana-main-web/build.mjs"], { env, stdio: "inherit", windowsHide: true });
if (build.status !== 0) throw new Error("Public website build failed.");

const children = [];
let stopping = false;
function stop(code) {
  if (stopping) return;
  stopping = true;
  process.exitCode = code;
  for (const child of children) child.kill();
}
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => stop(0));

function start(file) {
  const childEnv = { ...env };
  if (!file.includes("/identity-access/")) {
    delete childEnv.ADMIN_MASTER_PASSWORD;
    delete childEnv.ADMIN_MASTER_EMAIL;
    delete childEnv.HUB_KYC_ENCRYPTION_KEY;
  }
  const child = spawn(process.execPath, [file], { env: childEnv, stdio: "inherit", windowsHide: true });
  children.push(child);
  child.once("exit", code => {
    if (stopping) return;
    console.error(file + " exited unexpectedly (" + code + ").");
    stop(1);
  });
  child.once("error", error => {
    console.error(error.message);
    stop(1);
  });
}

async function waitFor(url) {
  const deadline = Date.now() + 10000;
  while (!stopping && Date.now() < deadline) {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(750) });
      await response.body?.cancel();
      if (response.ok) return;
    } catch {
      // Startup is still in progress.
    }
    await delay(200);
  }
  throw new Error("Service did not become ready at " + url);
}

try {
  start("backend/services/identity-access/server.mjs");
  await waitFor(env.IDENTITY_ORIGIN + "/readyz");
  start("backend/services/operations/server.mjs");
  await waitFor(operationsUrl + "/readyz");
  if (!stopping) {
    start("backend/gateway/server.mjs");
    await waitFor(gatewayUrl + "/readyz");
    if (!stopping) {
      start("platform/preview.mjs");
      await waitFor(previewUrl + "/preview-healthz");
      console.log("Offline gateway ready at " + gatewayUrl);
      console.log("Public site at " + previewUrl + "/");
      console.log("Admin panel at " + previewUrl + "/admin/");
    }
  }
} catch (error) {
  if (!stopping) console.error(error.message);
  stop(1);
}
