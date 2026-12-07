import { createServer, request } from "node:http";
import { readFile, stat } from "node:fs/promises";
import { extname, resolve, sep } from "node:path";

const publicRoot = resolve("frontend/rawaana-main-web/dist");
const adminRoot = resolve("frontend/rawaana-admin-web");
const types = new Map([[".html","text/html; charset=utf-8"],[".css","text/css; charset=utf-8"],[".js","text/javascript; charset=utf-8"],[".svg","image/svg+xml"],[".png","image/png"],[".jpg","image/jpeg"],[".webp","image/webp"],[".ico","image/x-icon"],[".woff2","font/woff2"]]);
const gateway = new URL("http://127.0.0.1:" + process.env.GATEWAY_PORT);
function forwardApi(req, res) {
  const headers = {};
  for (const name of ["authorization", "content-type", "content-length", "accept"]) {
    if (req.headers[name]) headers[name] = req.headers[name];
  }
  const upstream = request({ hostname: gateway.hostname, port: gateway.port, path: req.url, method: req.method, headers }, response => {
    res.writeHead(response.statusCode, response.headers);
    response.on("error", () => res.destroy());
    response.pipe(res);
  });
  upstream.setTimeout(8000, () => upstream.destroy());
  upstream.on("error", () => {
    if (res.headersSent) { res.destroy(); return; }
    res.writeHead(502, { "Content-Type": "application/json", "Cache-Control": "no-store" });
    res.end(JSON.stringify({ error: "gateway_unavailable" }));
  });
  res.once("close", () => { if (!res.writableFinished) upstream.destroy(); });
  req.pipe(upstream);
}

const escapeHtml = value => String(value).replace(/[&<>"']/g, char =>
  ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[char]);

async function renderCities(content) {
  try {
    const response = await fetch(new URL("/api/v1/cities", gateway), { signal: AbortSignal.timeout(1500) });
    if (!response.ok) { await response.body?.cancel(); return content; }
    const { cities } = await response.json();
    if (!Array.isArray(cities)) return content;
    const cards = cities.map(city => `<article class="network-card">
      <h2><a href="../city/?id=${encodeURIComponent(city.id)}">${escapeHtml(city.city)}</a></h2>
      <p>${escapeHtml(city.region)} &middot; ${escapeHtml(city.country)}</p>
    </article>`).join("");
    const text = cities.length ? "" : "No matching entries are published.";
    return content.toString("utf8")
      .replace(/(<div [^>]*data-live-directory="cities"[^>]*>)<\/div>/, (_, opening) => opening + cards + "</div>")
      .replace(/(<p [^>]*data-network-status[^>]*>)[^<]*(<\/p>)/, (_, opening, closing) => opening + text + closing);
  } catch {
    return content;
  }
}

const server = createServer(async (req, res) => {
  try {
    if (req.url?.startsWith("/api/")) { forwardApi(req, res); return; }
    if (!["GET","HEAD"].includes(req.method)) { res.writeHead(405).end(); return; }
    let pathname = decodeURIComponent(new URL("http://preview.local" + req.url).pathname);
    if (pathname === "/preview-healthz") { res.writeHead(200).end(); return; }
    if (pathname === "/admin") { res.writeHead(302, { Location: "/admin/" }).end(); return; }
    const admin = pathname.startsWith("/admin/");
    if (admin) pathname = pathname.slice("/admin".length);
    const root = admin ? adminRoot : publicRoot;
    let file = resolve(root, "." + pathname);
    if (file !== root && !file.startsWith(root + sep)) { res.writeHead(403).end(); return; }
    if ((await stat(file)).isDirectory()) {
      if (!pathname.endsWith("/")) {
        res.writeHead(302, { Location: new URL("http://preview.local" + req.url).pathname + "/" }).end();
        return;
      }
      file = resolve(file, "index.html");
    }
    const ext = extname(file);
    const type = types.get(ext);
    if (!type) { res.writeHead(404).end(); return; }
    let content = await readFile(file);
    if (!admin && pathname === "/cities/" && req.method === "GET") content = await renderCities(content);
    res.writeHead(200, { "Content-Type": type, "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" });
    res.end(req.method === "HEAD" ? undefined : content);
  } catch {
    res.writeHead(404).end("Page not found.");
  }
});
server.listen(Number(process.env.PREVIEW_PORT), "127.0.0.1");
