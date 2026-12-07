import { createServer } from "node:http";
import { randomUUID } from "node:crypto";
import { normalizeSearch, openHubRepository, validPostalCode } from "./hub-repository.mjs";

const repository = openHubRepository(process.env.OPERATIONS_SQLITE_PATH ?? ":memory:");

const pinPattern = /^[1-9][0-9]{5}$/;
const idPattern = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
const text = (value, max) => typeof value === "string" && value.trim().length <= max ? value.trim() : null;
const identityOrigin = process.env.IDENTITY_ORIGIN;
const validCoordinates = (latitude, longitude) =>
  latitude == null && longitude == null ||
  Number.isFinite(latitude) && Math.abs(latitude) <= 90 && Number.isFinite(longitude) && Math.abs(longitude) <= 180;

function validate(type, body) {
  if (!body || typeof body !== "object") return null;
  if (type === "countries") {
    const country = text(body.country, 2)?.toUpperCase(), name = text(body.name, 100);
    const currency = text(body.currency, 3)?.toUpperCase();
    const callingCode = text(body.callingCode, 4);
    return country && /^[A-Z]{2}$/.test(country) && name && Intl.supportedValuesOf("currency").includes(currency) &&
      /^\+[1-9][0-9]{0,2}$/.test(callingCode ?? "") ? { country, name, currency, callingCode } : null;
  }
  if (type === "states") {
    const country = text(body.country, 2), region = text(body.region, 100);
    return country && /^[A-Z]{2}$/.test(country) && region ? { country, region } : null;
  }
  if (type === "cities") {
    const city = text(body.city, 100), region = text(body.region, 100), country = text(body.country, 2);
    const id = text(body.id, 64);
    const { latitude, longitude } = body;
    return id && idPattern.test(id) && city && region && /^[A-Z]{2}$/.test(country ?? "") &&
      validCoordinates(latitude, longitude) && (latitude === undefined) === (longitude === undefined)
      ? { id, city, region, country, latitude, longitude } : null;
  }
  const cityId = text(body.cityId, 64);
  if (!cityId || !idPattern.test(cityId)) return null;
  const country = text(body.country, 2), region = text(body.region, 100);
  if (!country || !/^[A-Z]{2}$/.test(country) || !region) return null;
  if (type === "coverage") {
    const pin = text(body.pin, 16)?.toUpperCase();
    const outerArea = body.outerArea === true;
    const surcharge = text(body.surcharge ?? "", 20) ?? "";
    return validPostalCode(country, pin) && (!outerArea || /^\d{1,8}(?:\.\d{1,3})?$/.test(surcharge))
      ? { cityId, country, region, pin, outerArea, surcharge } : null;
  }
  if (type === "routes") {
    const allowed = ["Hub collection", "Doorstep delivery", "Business pickup"];
    const services = body.services ?? [body.service];
    const originCityId = text(body.originCityId, 64);
    return Array.isArray(services) && services.length > 0 && services.length <= allowed.length &&
      services.every(service => allowed.includes(service)) && new Set(services).size === services.length &&
      idPattern.test(originCityId ?? "") && originCityId !== cityId && (body.enabled === undefined || typeof body.enabled === "boolean") &&
      (body.twoWay === undefined || typeof body.twoWay === "boolean")
      ? { cityId, country, region, originCityId, services, enabled: body.enabled, twoWay: body.twoWay ?? false } : null;
  }
  const id = text(body.id, 64), name = text(body.name, 100);
  const address = text(body.address ?? "", 300), hours = text(body.hours ?? "", 120), contact = text(body.contact ?? "", 120);
  const managerName = body.managerName === undefined ? undefined : text(body.managerName, 100);
  const managerContact = body.managerContact === undefined ? undefined : text(body.managerContact, 35);
  const managerPhoneValid = managerContact === undefined || managerContact === "" ||
    (managerContact !== null && /^\+?[0-9][0-9(). -]*$/.test(managerContact) && managerContact.replace(/\D/g, "").length >= 6);
  const postalCode = text(body.postalCode, 16)?.toUpperCase();
  const latitude = body.latitude ?? null, longitude = body.longitude ?? null;
  const locationValid = latitude === null && longitude === null ||
    Number.isFinite(latitude) && Math.abs(latitude) <= 90 && Number.isFinite(longitude) && Math.abs(longitude) <= 180;
  return id && idPattern.test(id) && name && ["planned", "open"].includes(body.status) && address
    && [hours, contact, managerName].every(value => value !== null) && managerPhoneValid && validPostalCode(country, postalCode) && locationValid
    ? { id, name, cityId, country, region, status: body.status, address, hours, contact, managerName, managerContact, postalCode, latitude, longitude } : null;
}

const server = createServer({ requestTimeout: 10000, headersTimeout: 5000 }, async (req, res) => {
  const requestId = /^[0-9a-f-]{36}$/i.test(req.headers["x-request-id"] ?? "") ? req.headers["x-request-id"] : randomUUID();
  const json = (status, body) => {
    res.writeHead(status, { "Content-Type": "application/json; charset=utf-8", "X-Request-Id": requestId, "Cache-Control": "no-store" });
    res.end(JSON.stringify(body));
  };
  if (!req.url?.startsWith("/")) return json(400, { error: "invalid_request_target" });
  const { pathname, searchParams } = new URL("http://operations.local" + req.url);
  try {
    const admin = /^\/api\/v1\/admin\/(overview|network|network-status|countries|states|cities|hubs|coverage|routes)$/.exec(pathname);
    if (admin && req.method === (["overview", "network"].includes(admin[1]) ? "GET" : "PUT")) {
      if (!identityOrigin) return json(503, { error: "identity_unavailable" });
      if (!/^Bearer [a-f0-9]{64}$/.test(req.headers.authorization ?? "")) {
        return json(401, { error: "authentication_required" });
      }
      let verifying;
      try {
        verifying = await fetch(new URL("/api/v1/admin/session", identityOrigin), {
          headers: { Authorization: req.headers.authorization }, signal: AbortSignal.timeout(1000), redirect: "error"
        });
      } catch {
        return json(503, { error: "identity_unavailable" });
      }
      if (!verifying.ok) {
        await verifying.body?.cancel();
        return json(verifying.status === 401 ? 401 : 503, { error: verifying.status === 401 ? "authentication_required" : "identity_unavailable" });
      }
      const { account } = await verifying.json();
      if (admin[1] === "overview") return json(200, await repository.overview());
      if (admin[1] === "network") return json(200, await repository.serviceabilityCatalog(["super_admin", "admin"].includes(account.role)));
      if (!["super_admin", "admin"].includes(account.role) || (admin[1] === "network-status" && account.role !== "super_admin")) {
        return json(403, { error: "forbidden" });
      }

      let data;
      try {
        const chunks = [];
        let size = 0;
        for await (const chunk of req) {
          size += chunk.length;
          if (size > 4096) return json(413, { error: "body_too_large" });
          chunks.push(chunk);
        }
        data = JSON.parse(Buffer.concat(chunks).toString("utf8"));
      } catch {
        return json(400, { error: "invalid_request" });
      }
      if (admin[1] === "network-status") {
        if (!data || !["countries", "states", "cities", "hubs", "coverage", "routes"].includes(data.resource) ||
            !["active", "inactive", "deleted"].includes(data.status) || typeof data.key !== "string" ||
            !data.key || data.key.length > 300) return json(400, { error: "invalid_network_status" });
        if (!await repository.changeStatus(data.resource, data.key, data.status, account.id)) {
          return json(404, { error: "network_record_not_found" });
        }
        return json(200, { status: data.status });
      }
      const input = validate(admin[1], data);
      if (admin[1] === "routes" && input && account.role !== "super_admin") delete input.enabled;
      if (!input) return json(400, { error: admin[1] === "routes" ? "invalid_route_details" : "invalid_network_record" });
      if (!await repository.publish(admin[1], input, account.id)) return json(400, { error: admin[1] === "routes" ? "route_city_unavailable" : "invalid_city" });
      return json(200, { status: "published" });
    }
    if (req.method !== "GET") {
      res.setHeader("Allow", "GET");
      return json(405, { error: "method_not_allowed" });
    }
    if (pathname === "/healthz" || pathname === "/readyz") return json(200, { status: "ok", service: "operations" });
    if (pathname === "/api/v1/network/revision") return json(200, { revision: await repository.revision() });
    if (pathname === "/api/v1/route-map") return json(200, await repository.routeMap());
    if (/^\/api\/v1\/cities\/?$/.test(pathname)) return json(200, { cities: await repository.cities(searchParams.get("id")) });
    if (pathname === "/api/v1/coverage/suggestions") {
      const country = (searchParams.get("country") ?? "IN").trim().toUpperCase();
      const prefix = (searchParams.get("prefix") ?? "").trim().toUpperCase();
      const validPrefix = country === "IN" ? /^[1-9][0-9]{2,5}$/.test(prefix) : /^[A-Z0-9][A-Z0-9 -]{1,15}$/.test(prefix);
      if (!/^[A-Z]{2}$/.test(country) || !validPrefix) return json(400, { error: "invalid_postal_prefix" });
      return json(200, { suggestions: await repository.coverageSuggestions(country, prefix) });
    }
    if (/^\/api\/v1\/coverage\/?$/.test(pathname)) {
      const country = (searchParams.get("country") ?? "IN").trim().toUpperCase();
      const pin = (searchParams.get("pin") ?? "").trim().toUpperCase();
      if (!/^[A-Z]{2}$/.test(country) || !validPostalCode(country, pin)) return json(400, { error: "invalid_postal_code" });
      const coverage = await repository.coverage(country, pin);
      return json(200, { serviceable: Boolean(coverage), coverage: coverage ?? null });
    }
    if (/^\/api\/v1\/routes\/?$/.test(pathname)) {
      const originCityId = searchParams.get("originCityId");
      const destinationCityId = searchParams.get("destinationCityId");
      if (originCityId || destinationCityId) {
        if (!idPattern.test(originCityId ?? "") || !idPattern.test(destinationCityId ?? "")) return json(400, { error: "invalid_route" });
        return json(200, { routes: await repository.routes("", "", "", "", originCityId, destinationCityId) });
      }
      const origin = searchParams.get("origin") ?? "", destination = searchParams.get("destination") ?? "";
      const city = searchParams.get("city")?.trim() ?? "", region = searchParams.get("region")?.trim() ?? "";
      if (!pinPattern.test(origin) || (destination && !pinPattern.test(destination)) ||
          (!destination && !city && !region) || city.length > 100 || region.length > 100) {
        return json(400, { error: "invalid_route" });
      }
      return json(200, { routes: await repository.routes(origin, destination, city, region) });
    }
    const detail = /^\/api\/v1\/hubs\/([a-z0-9-]+)\/?$/.exec(pathname);
    if (detail) {
      const hub = await repository.get(detail[1]);
      return hub ? json(200, { hub }) : json(404, { error: "hub_not_found" });
    }
    if (pathname !== "/api/v1/hubs" && pathname !== "/api/v1/hubs/") return json(404, { error: "not_found" });

    const query = normalizeSearch(searchParams.get("q") ?? "");
    const country = (searchParams.get("country") ?? "").toUpperCase();
    const region = (searchParams.get("region") ?? "").trim();
    const cityId = (searchParams.get("cityId") ?? "").trim();
    const limit = searchParams.get("limit") ?? "20";
    const after = searchParams.get("after") ?? "";
    if (query.length > 100 || region.length > 100 || (cityId && !/^[a-z0-9-]{1,64}$/.test(cityId)) || (country && !/^[A-Z]{2}$/.test(country)) ||
        !/^[1-9]\d?$|^100$/.test(limit) || (after && !/^[a-z0-9-]+$/.test(after))) {
      return json(400, { error: "invalid_query" });
    }

    return json(200, await repository.list({ country, region, cityId, after, terms: query.split(/\s+/).filter(Boolean), limit: Number(limit) }));
  } catch (error) {
    console.error(JSON.stringify({ service: "operations", event: "hub_read_failed", requestId, code: error.code ?? error.name }));
    return json(503, { error: "hub_directory_unavailable" });
  }
});

const port = Number(process.env.OPERATIONS_PORT ?? 4301);
server.listen(port, process.env.OPERATIONS_HOST ?? "127.0.0.1", () => {
  console.log(JSON.stringify({ service: "operations", event: "listening", port: server.address().port }));
});
for (const signal of ["SIGTERM", "SIGINT"]) process.once(signal, () => server.close(() => repository.close()));
