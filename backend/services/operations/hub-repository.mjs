import { mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { lifecycleKey, openNetworkLifecycle } from "./network-lifecycle.mjs";

export const validPostalCode = (country, postalCode) => typeof postalCode === "string" && (country === "IN"
  ? /^[1-9][0-9]{5}$/.test(postalCode) : /^[A-Z0-9][A-Z0-9 -]{1,14}[A-Z0-9]$/.test(postalCode));
export const normalizeSearch = value => value.trim().normalize("NFKC").toLowerCase();
const fields = ["id", "name", "city", "region", "country", "status"];
const columns = fields.join(", ");

export function openHubRepository(filename) {
  if (filename !== ":memory:") mkdirSync(dirname(filename), { recursive: true });
  const db = new DatabaseSync(filename);
  db.exec(`
    PRAGMA foreign_keys = ON;
    PRAGMA busy_timeout = 1000;
    PRAGMA journal_mode = WAL;
    CREATE TABLE IF NOT EXISTS countries (
      code TEXT PRIMARY KEY, name TEXT NOT NULL, currency TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS states (
      country TEXT NOT NULL REFERENCES countries(code), region TEXT NOT NULL, PRIMARY KEY(country, region)
    );
    CREATE TABLE IF NOT EXISTS hubs (
      id TEXT PRIMARY KEY, name TEXT NOT NULL, city TEXT NOT NULL, region TEXT NOT NULL,
      country TEXT NOT NULL, status TEXT NOT NULL CHECK (status IN ('planned', 'open')),
      search_text TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS hubs_country_id ON hubs(country, id);
    CREATE TABLE IF NOT EXISTS cities (
      id TEXT PRIMARY KEY, city TEXT NOT NULL, region TEXT NOT NULL, country TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS hub_details (
      hub_id TEXT PRIMARY KEY REFERENCES hubs(id), city_id TEXT NOT NULL REFERENCES cities(id),
      address TEXT NOT NULL, hours TEXT NOT NULL, contact TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS delivery_coverage (
      pin TEXT PRIMARY KEY, city_id TEXT NOT NULL REFERENCES cities(id)
    );
    CREATE TABLE IF NOT EXISTS shipping_routes (
      origin_pin TEXT NOT NULL, destination_pin TEXT NOT NULL, city_id TEXT NOT NULL REFERENCES cities(id),
      service TEXT NOT NULL, PRIMARY KEY (origin_pin, destination_pin, service)
    );
    CREATE TABLE IF NOT EXISTS city_routes (
      origin_city_id TEXT NOT NULL REFERENCES cities(id), destination_city_id TEXT NOT NULL REFERENCES cities(id),
      service TEXT NOT NULL, PRIMARY KEY (origin_city_id, destination_city_id, service),
      CHECK(origin_city_id <> destination_city_id)
    );
    CREATE TABLE IF NOT EXISTS network_audit (
      id INTEGER PRIMARY KEY, actor_id TEXT NOT NULL, resource TEXT NOT NULL, resource_key TEXT NOT NULL,
      changed_at TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS seed_versions (name TEXT PRIMARY KEY);
  `);
  // Retire the original demo records once, only when they still match the seed.
  db.exec("BEGIN IMMEDIATE");
  try {
    if (!db.prepare("PRAGMA table_info(countries)").all().some(col => col.name === "calling_code")) {
      db.exec("ALTER TABLE countries ADD COLUMN calling_code TEXT NOT NULL DEFAULT ''");
    }
    const hubColumns = new Set(db.prepare("PRAGMA table_info(hub_details)").all().map(col => col.name));
    if (!hubColumns.has("postal_code")) db.exec("ALTER TABLE hub_details ADD COLUMN postal_code TEXT NOT NULL DEFAULT ''");
    if (!hubColumns.has("latitude")) db.exec("ALTER TABLE hub_details ADD COLUMN latitude REAL");
    if (!hubColumns.has("longitude")) db.exec("ALTER TABLE hub_details ADD COLUMN longitude REAL");
    if (!hubColumns.has("manager_name")) db.exec("ALTER TABLE hub_details ADD COLUMN manager_name TEXT NOT NULL DEFAULT ''");
    if (!hubColumns.has("manager_contact")) db.exec("ALTER TABLE hub_details ADD COLUMN manager_contact TEXT NOT NULL DEFAULT ''");
    if (!db.prepare("PRAGMA table_info(delivery_coverage)").all().some(col => col.name === "country")) {
      db.exec(`CREATE TABLE delivery_coverage_v2 (
        country TEXT NOT NULL, pin TEXT NOT NULL, city_id TEXT NOT NULL REFERENCES cities(id),
        PRIMARY KEY (country, pin)
      );
      INSERT INTO delivery_coverage_v2 (country, pin, city_id)
        SELECT c.country, d.pin, d.city_id FROM delivery_coverage d JOIN cities c ON c.id=d.city_id;
      DROP TABLE delivery_coverage;
      ALTER TABLE delivery_coverage_v2 RENAME TO delivery_coverage;`);
    }
    if (db.prepare("SELECT 1 FROM seed_versions WHERE name = 'hub-directory-v1'").get() &&
        !db.prepare("SELECT 1 FROM seed_versions WHERE name = 'retire-demo-network-v1'").get()) {
      const demos = [
        ["delhi", "Delhi Hub", "Delhi", "National Capital Territory of Delhi"],
        ["jalandhar", "Jalandhar Hub", "Jalandhar", "Punjab"]
      ];
      const unchangedHub = db.prepare(`SELECT 1 FROM hubs h WHERE h.id=? AND h.name=? AND h.city=? AND h.region=?
        AND h.country='IN' AND h.status='planned'
        AND NOT EXISTS (SELECT 1 FROM network_audit a WHERE a.resource='hubs' AND a.resource_key=h.id)
        AND NOT EXISTS (SELECT 1 FROM hub_details d WHERE d.hub_id=h.id
          AND (d.city_id<>h.id OR d.address<>'' OR d.hours<>'' OR d.contact<>''))`);
      const deleteDetails = db.prepare("DELETE FROM hub_details WHERE hub_id=?");
      const deleteHub = db.prepare("DELETE FROM hubs WHERE id=?");
      const deleteCity = db.prepare(`DELETE FROM cities WHERE id=? AND city=? AND region=? AND country='IN'
        AND NOT EXISTS (SELECT 1 FROM network_audit a WHERE a.resource='cities' AND a.resource_key=cities.id)
        AND NOT EXISTS (SELECT 1 FROM hubs h WHERE h.id=cities.id)
        AND NOT EXISTS (SELECT 1 FROM hub_details d WHERE d.city_id=cities.id)
        AND NOT EXISTS (SELECT 1 FROM delivery_coverage p WHERE p.city_id=cities.id)
        AND NOT EXISTS (SELECT 1 FROM shipping_routes r WHERE r.city_id=cities.id)`);
      for (const [id, name, city, region] of demos) {
        if (unchangedHub.get(id, name, city, region)) {
          deleteDetails.run(id);
          deleteHub.run(id);
          deleteCity.run(id, city, region);
        }
      }
      db.prepare("INSERT INTO seed_versions VALUES ('retire-demo-network-v1')").run();
    }
    if (!db.prepare("PRAGMA table_info(city_routes)").all().some(col => col.name === "enabled")) {
      db.exec("ALTER TABLE city_routes ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0, 1))");
    }
    const coverageColumns = new Set(db.prepare("PRAGMA table_info(delivery_coverage)").all().map(col => col.name));
    if (!coverageColumns.has("surcharge_minor")) db.exec("ALTER TABLE delivery_coverage ADD COLUMN surcharge_minor INTEGER NOT NULL DEFAULT 0");
    if (!coverageColumns.has("surcharge_currency")) db.exec("ALTER TABLE delivery_coverage ADD COLUMN surcharge_currency TEXT");
    if (!coverageColumns.has("is_outer_area")) db.exec("ALTER TABLE delivery_coverage ADD COLUMN is_outer_area INTEGER NOT NULL DEFAULT 0");
    db.exec(`
      INSERT OR IGNORE INTO countries (code, name, currency, calling_code)
        SELECT DISTINCT country, country, CASE WHEN country='IN' THEN 'INR' ELSE '' END,
          CASE WHEN country='IN' THEN '+91' ELSE '' END FROM cities;
      UPDATE countries SET calling_code='+91' WHERE code='IN' AND calling_code='';
      INSERT OR IGNORE INTO states (country, region) SELECT DISTINCT country, region FROM cities;
    `);
    if (!db.prepare("PRAGMA table_info(network_audit)").all().some(col => col.name === "action")) {
      db.exec("ALTER TABLE network_audit ADD COLUMN action TEXT NOT NULL DEFAULT 'published'");
    }
    db.exec("COMMIT");
  } catch (error) {
    db.exec("ROLLBACK");
    db.close();
    throw error;
  }

  const cityColumns = new Set(db.prepare("PRAGMA table_info(cities)").all().map(column => column.name));
  if (!cityColumns.has("latitude")) db.exec("ALTER TABLE cities ADD COLUMN latitude REAL");
  if (!cityColumns.has("longitude")) db.exec("ALTER TABLE cities ADD COLUMN longitude REAL");
  const routeColumns = new Set(db.prepare("PRAGMA table_info(shipping_routes)").all().map(column => column.name));
  if (!routeColumns.has("origin_city_id")) db.exec("ALTER TABLE shipping_routes ADD COLUMN origin_city_id TEXT REFERENCES cities(id)");

  const lifecycle = openNetworkLifecycle(db);
  const activeCity = db.prepare("SELECT * FROM active_cities WHERE id = ?");
  const directoryCities = `SELECT c.*, EXISTS (SELECT 1 FROM active_hub_details h WHERE h.city_id=c.id) AS hasHub FROM active_cities c`;
  const byId = db.prepare(`SELECT h.*, d.city_id AS cityId, d.address, d.hours, d.contact, d.manager_name AS managerName, d.manager_contact AS managerContact, d.postal_code AS postalCode, d.latitude, d.longitude
    FROM active_hubs h JOIN hub_details d ON d.hub_id = h.id WHERE h.id = ?`);
  const findCity = db.prepare("SELECT * FROM cities WHERE id = ?");
  function publish(type, input, actor) {
    db.exec("BEGIN IMMEDIATE");
    try {
      const services = type === "routes" ? input.services ?? [input.service] : [];
      const directions = [{ originCityId: input.originCityId, cityId: input.cityId }];
      if (type === "routes" && input.twoWay) directions.push({ originCityId: input.cityId, cityId: input.originCityId });
      const routeServices = type === "routes" ? directions.flatMap(direction => services.map(service => ({ ...direction, service }))) : [];
      const recordKeys = type === "routes" ? routeServices.map(lifecycleKey.routes) : [lifecycleKey[type](input)];
      if (!recordKeys.length || (type !== "routes" && recordKeys.some(key => lifecycle.status(type, key) === "deleted"))) {
        db.exec("ROLLBACK");
        return false;
      }
      if (type === "countries") {
        db.prepare(`INSERT INTO countries (code, name, currency, calling_code) VALUES (?, ?, ?, ?) ON CONFLICT(code) DO UPDATE SET
          name=excluded.name, currency=excluded.currency, calling_code=excluded.calling_code`)
          .run(input.country, input.name, input.currency, input.callingCode);
      } else if (type === "states") {
        if (!db.prepare("SELECT 1 FROM active_countries WHERE code=?").get(input.country)) {
          db.exec("ROLLBACK");
          return false;
        }
        db.prepare("INSERT OR IGNORE INTO states VALUES (?, ?)").run(input.country, input.region);
      } else if (type === "cities") {
        if (!db.prepare("SELECT 1 FROM active_states WHERE country=? AND region=?").get(input.country, input.region)) {
          db.exec("ROLLBACK");
          return false;
        }
        const previous = findCity.get(input.id);
        if (previous && previous.country !== input.country) {
          db.exec("ROLLBACK");
          return false;
        }
        db.prepare(`INSERT INTO cities (id, city, region, country, latitude, longitude) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET
          city=excluded.city, region=excluded.region, country=excluded.country,
          latitude=excluded.latitude, longitude=excluded.longitude`).run(input.id, input.city, input.region, input.country,
            input.latitude === undefined ? previous?.latitude ?? null : input.latitude,
            input.longitude === undefined ? previous?.longitude ?? null : input.longitude);
        const related = db.prepare("SELECT id, name FROM hubs WHERE id IN (SELECT hub_id FROM hub_details WHERE city_id = ?)").all(input.id);
        const sync = db.prepare("UPDATE hubs SET city=?, region=?, country=?, search_text=? WHERE id=?");
        for (const hub of related) sync.run(input.city, input.region, input.country, normalizeSearch([hub.name, input.city, input.region].join(" ")), hub.id);
      } else {
        const city = activeCity.get(input.cityId);
        const origin = type === "routes" ? activeCity.get(input.originCityId) : null;
        if (!city || (type === "routes" && (!origin || origin.id === city.id)) ||
            (input.country && input.country !== city.country) || (input.region && input.region !== city.region) ||
            (type === "hubs" && !validPostalCode(city.country, input.postalCode)) ||
            (type === "coverage" && !validPostalCode(city.country, input.pin))) {
          db.exec("ROLLBACK");
          return false;
        }
        if (type === "hubs") {
          db.prepare(`INSERT INTO hubs VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET
            name=excluded.name, city=excluded.city, region=excluded.region, country=excluded.country,
            status=excluded.status, search_text=excluded.search_text`)
            .run(input.id, input.name, city.city, city.region, city.country, input.status,
              normalizeSearch([input.name, city.city, city.region].join(" ")));
          const existing = db.prepare("SELECT manager_name, manager_contact FROM hub_details WHERE hub_id=?").get(input.id);
          db.prepare(`INSERT INTO hub_details (hub_id, city_id, address, hours, contact, postal_code, latitude, longitude, manager_name, manager_contact)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(hub_id) DO UPDATE SET
            city_id=excluded.city_id, address=excluded.address, hours=excluded.hours, contact=excluded.contact,
            postal_code=excluded.postal_code, latitude=excluded.latitude, longitude=excluded.longitude,
            manager_name=excluded.manager_name, manager_contact=excluded.manager_contact`)
            .run(input.id, input.cityId, input.address, input.hours, input.contact, input.postalCode, input.latitude, input.longitude,
              input.managerName ?? existing?.manager_name ?? "", input.managerContact ?? existing?.manager_contact ?? "");
        } else if (type === "coverage") {
          const currency = db.prepare("SELECT currency FROM countries WHERE code=?").get(city.country)?.currency;
          let surchargeMinor = 0;
          if (input.outerArea) {
            const decimals = currency ? new Intl.NumberFormat("en", { style: "currency", currency }).resolvedOptions().maximumFractionDigits : -1;
            const [whole, fraction = ""] = input.surcharge.split(".");
            if (decimals < 0 || fraction.length > decimals) { db.exec("ROLLBACK"); return false; }
            surchargeMinor = Number(whole) * (10 ** decimals) + Number(fraction.padEnd(decimals, "0"));
            if (!Number.isSafeInteger(surchargeMinor) || surchargeMinor <= 0) { db.exec("ROLLBACK"); return false; }
          }
          db.prepare(`INSERT INTO delivery_coverage (country, pin, city_id, is_outer_area, surcharge_minor, surcharge_currency)
            VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(country, pin) DO UPDATE SET city_id=excluded.city_id,
            is_outer_area=excluded.is_outer_area, surcharge_minor=excluded.surcharge_minor, surcharge_currency=excluded.surcharge_currency`)
            .run(city.country, input.pin, input.cityId, input.outerArea ? 1 : 0, surchargeMinor, input.outerArea ? currency : null);
        } else {
          const saveRoute = db.prepare(`INSERT INTO city_routes (origin_city_id, destination_city_id, service, enabled)
            VALUES (?, ?, ?, ?) ON CONFLICT(origin_city_id, destination_city_id, service) DO UPDATE SET enabled=CASE WHEN ? THEN excluded.enabled ELSE city_routes.enabled END`);
          for (const route of routeServices) {
            saveRoute.run(route.originCityId, route.cityId, route.service, input.enabled === false ? 0 : 1, input.enabled === undefined ? 0 : 1);
            lifecycle.republishRoute(lifecycleKey.routes(route));
          }
        }
      }
      const audit = db.prepare("INSERT INTO network_audit (actor_id, resource, resource_key, changed_at) VALUES (?, ?, ?, ?)");
      const changedAt = new Date().toISOString();
      for (const key of recordKeys) audit.run(actor, type, key, changedAt);
      db.exec("COMMIT");
      return true;
    } catch (error) {
      db.exec("ROLLBACK");
      throw error;
    }
  }
  return {
    async get(id) {
      const row = byId.get(id);
      if (row) delete row.search_text;
      return row;
    },
    async cities(id) {
      const rows = id ? db.prepare(directoryCities + " WHERE c.id = ?").all(id)
        : db.prepare(directoryCities + " ORDER BY c.country, c.city, c.id").all();
      return rows.map(row => ({ ...row, hasHub: Boolean(row.hasHub) }));
    },
    async coverageSuggestions(country, prefix) {
      return db.prepare(`SELECT p.pin, c.city, c.region FROM active_coverage p
        JOIN active_cities c ON c.id=p.city_id
        WHERE p.country=? AND p.pin>=? AND p.pin<? ORDER BY p.pin LIMIT 20`)
        .all(country, prefix, prefix + "\uffff");
    },
    async coverage(country, pin) {
      return db.prepare("SELECT dc.pin, c.*, dc.is_outer_area AS outerArea, dc.surcharge_minor AS surchargeMinor, dc.surcharge_currency AS surchargeCurrency FROM active_coverage dc JOIN cities c ON c.id=dc.city_id WHERE dc.country=? AND dc.pin=?").get(country, pin);
    },
    async routes(origin, destination, city, region, originCityId, destinationCityId) {
      if (originCityId && destinationCityId) {
        return db.prepare(`SELECT c.city, c.region, r.service, r.origin_city_id AS originCityId, r.destination_city_id AS cityId
          FROM active_city_routes r JOIN cities c ON c.id=r.destination_city_id
          WHERE r.enabled=1 AND r.origin_city_id=? AND r.destination_city_id=? ORDER BY r.service`).all(originCityId, destinationCityId);
      }
      const legacy = db.prepare(`SELECT r.destination_pin AS destination, c.city, c.region, r.service,
        CASE WHEN r.service='Doorstep delivery' AND ?<>'' THEN p.surcharge_minor ELSE 0 END AS surchargeMinor,
        CASE WHEN r.service='Doorstep delivery' AND ?<>'' THEN p.surcharge_currency ELSE NULL END AS surchargeCurrency
        FROM active_pin_routes r JOIN cities c ON c.id=r.city_id
        LEFT JOIN active_coverage p ON p.country=c.country AND p.pin=r.destination_pin AND p.city_id=c.id
        WHERE r.origin_pin=?
        AND (? = '' OR r.destination_pin=?) AND instr(lower(c.city), lower(?))>0 AND instr(lower(c.region), lower(?))>0
        ORDER BY r.destination_pin, r.service LIMIT 100`).all(destination, destination, origin, destination, destination, city, region);
      const candidates = db.prepare(`WITH locations AS (
          SELECT pin, city_id FROM active_coverage WHERE country='IN'
          UNION SELECT postal_code, city_id FROM active_hub_details d JOIN cities c ON c.id=d.city_id WHERE c.country='IN'
        )
        SELECT DISTINCT c.city, c.region, r.service, ? AS destination,
          CASE WHEN r.service='Doorstep delivery' THEN p.surcharge_minor ELSE 0 END AS surchargeMinor,
          CASE WHEN r.service='Doorstep delivery' THEN p.surcharge_currency ELSE NULL END AS surchargeCurrency
        FROM active_city_routes r JOIN cities c ON c.id=r.destination_city_id
        LEFT JOIN active_coverage p ON p.country=c.country AND p.pin=? AND p.city_id=c.id
        WHERE r.enabled=1 AND (SELECT COUNT(*) FROM locations WHERE pin=?)=1 AND
          r.origin_city_id IN (SELECT city_id FROM locations WHERE pin=?)
          AND (?='' OR ((SELECT COUNT(*) FROM locations WHERE pin=?)=1 AND
            r.destination_city_id IN (SELECT city_id FROM locations WHERE pin=?)))
          AND (r.service <> 'Doorstep delivery' OR ?='' OR p.city_id IS NOT NULL)
          AND instr(lower(c.city),lower(?))>0 AND instr(lower(c.region),lower(?))>0
        ORDER BY c.city,r.service LIMIT 100`).all(destination,destination,origin,origin,destination,destination,destination,destination,city,region);
      const combined = new Map(legacy.map(route => [JSON.stringify([route.destination, route.city, route.region, route.service]), route]));
      for (const route of candidates) combined.set(JSON.stringify([route.destination, route.city, route.region, route.service]), route);
      return [...combined.values()].slice(0, 100);
    },
    async routeMap() {
      const routes = db.prepare(`
        WITH pin_cities AS (
          SELECT postal_code AS pin, d.city_id FROM active_hub_details d JOIN cities c ON c.id=d.city_id WHERE c.country='IN'
          UNION SELECT pin, city_id FROM active_coverage WHERE country='IN'
        ), unique_pins AS (
          SELECT pin, MIN(city_id) AS city_id FROM pin_cities GROUP BY pin HAVING COUNT(*)=1
        )
        SELECT DISTINCT COALESCE(r.origin_city_id, p.city_id) AS originId, r.city_id AS destinationId
        FROM active_pin_routes r LEFT JOIN unique_pins p ON p.pin=r.origin_pin
        WHERE originId IS NOT NULL AND originId<>destinationId
        UNION SELECT origin_city_id, destination_city_id FROM active_city_routes WHERE enabled=1
        ORDER BY originId, destinationId`).all();
      const hubs = db.prepare(`SELECT d.city_id AS id, d.latitude, d.longitude FROM active_hub_details d
        JOIN active_hubs h ON h.id=d.hub_id WHERE h.country='IN' AND d.latitude IS NOT NULL AND d.longitude IS NOT NULL
        ORDER BY h.status='open' DESC, h.id`).all();
      const positions = new Map();
      for (const hub of hubs) if (!positions.has(hub.id)) positions.set(hub.id, hub);
      const cities = db.prepare("SELECT id, city, latitude, longitude FROM active_cities WHERE country='IN' ORDER BY id").all()
        .map(city => ({ ...city, latitude: city.latitude ?? positions.get(city.id)?.latitude ?? null,
          longitude: city.longitude ?? positions.get(city.id)?.longitude ?? null }));
      return { cities, routes };
    },
    async serviceabilityCatalog(includeManagerContacts = false) {
      const countries = db.prepare("SELECT code, name, currency, calling_code AS callingCode FROM countries ORDER BY name").all();
      const states = db.prepare("SELECT * FROM states ORDER BY country, region").all();
      const pins = db.prepare(`SELECT dc.pin, dc.city_id AS cityId, c.city, c.region, dc.country, dc.is_outer_area AS outerArea, dc.surcharge_minor AS surchargeMinor, dc.surcharge_currency AS surchargeCurrency
        FROM delivery_coverage dc JOIN cities c ON c.id=dc.city_id ORDER BY dc.pin LIMIT 500`).all();
      const routes = db.prepare(`SELECT r.origin_pin AS origin, r.destination_pin AS destination, r.city_id AS cityId, r.origin_city_id AS originCityId, r.service, c.city, c.region, c.country
        FROM shipping_routes r JOIN cities c ON c.id=r.city_id ORDER BY r.origin_pin, r.destination_pin, r.service LIMIT 500`).all();
      const cityRoutes = db.prepare(`SELECT r.origin_city_id AS originCityId, r.destination_city_id AS cityId, r.service,
        o.city AS originCity, o.country AS originCountry, o.region AS originRegion, c.city, c.region, c.country, r.enabled FROM city_routes r
        JOIN cities o ON o.id=r.origin_city_id JOIN cities c ON c.id=r.destination_city_id ORDER BY o.city,c.city,r.service LIMIT 500`).all();
      const cities = db.prepare("SELECT * FROM cities ORDER BY country, city, id").all();
      const hubs = db.prepare(`SELECT h.id,h.name,h.city,h.region,h.country,h.status,d.city_id AS cityId,
        d.address,d.hours,d.contact,d.postal_code AS postalCode,d.latitude,d.longitude
        ${includeManagerContacts ? ",d.manager_name AS managerName,d.manager_contact AS managerContact" : ""}
        FROM hubs h LEFT JOIN hub_details d ON d.hub_id=h.id ORDER BY h.id`).all();
      return {
        countries: lifecycle.records("countries", countries), states: lifecycle.records("states", states),
        cities: lifecycle.records("cities", cities), hubs: lifecycle.records("hubs", hubs),
        pins: lifecycle.records("coverage", pins), routes: lifecycle.records("routes", [...cityRoutes, ...routes])
      };
    },
    async revision() {
      return db.prepare("SELECT COALESCE(MAX(id), 0) AS revision FROM network_audit").get().revision;
    },
    async overview() {
      const counts = db.prepare(`SELECT
        (SELECT COUNT(*) FROM active_cities) AS cities,
        (SELECT COUNT(*) FROM active_hubs) AS hubs,
        (SELECT COUNT(*) FROM active_hubs WHERE status='open') AS openHubs,
        (SELECT COUNT(*) FROM active_coverage) AS pins,
        ((SELECT COUNT(*) FROM (SELECT DISTINCT origin_pin, destination_pin FROM active_pin_routes)) +
         (SELECT COUNT(*) FROM (SELECT DISTINCT origin_city_id, destination_city_id FROM active_city_routes WHERE enabled=1))) AS routes`).get();
      const days = db.prepare(`SELECT substr(changed_at, 1, 10) AS day, COUNT(*) AS changes
        FROM network_audit WHERE changed_at >= date('now', '-6 days')
        GROUP BY day ORDER BY day`).all();
      const activity = db.prepare(`SELECT resource, resource_key AS resourceKey, changed_at AS changedAt, action
        FROM network_audit ORDER BY id DESC LIMIT 8`).all();
      return { counts, days, activity };
    },
    publish,
    changeStatus: lifecycle.change,
    async list({ country, region, cityId, after, terms, limit }) {
      const filters = ["id > ?"];
      const args = [after];
      if (country) {
        filters.push("country = ?");
        args.push(country);
      }
      if (region) { filters.push("region = ?"); args.push(region); }
      if (cityId) { filters.push("id IN (SELECT hub_id FROM hub_details WHERE city_id = ?)"); args.push(cityId); }
      for (const term of terms) {
        filters.push("instr(search_text, ?) > 0");
        args.push(term);
      }
      const rows = db.prepare(`SELECT ${columns} FROM active_hubs WHERE ${filters.join(" AND ")} ORDER BY id LIMIT ?`)
        .all(...args, limit + 1);
      const hasMore = rows.length > limit;
      if (hasMore) rows.pop();
      return { hubs: rows, nextCursor: hasMore ? rows.at(-1).id : null };
    },
    close: () => db.close()
  };
}
