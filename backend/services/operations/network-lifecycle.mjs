const stateKey = "s.country || ':' || s.region";
const coverageKey = "p.country || ':' || p.pin";
const cityRouteKey = "json_array('city',r.origin_city_id,r.destination_city_id,r.service)";
const pinRouteKey = "json_array('pin',r.origin_pin,r.destination_pin,r.service)";
const visible = (resource, key) => `NOT EXISTS (
  SELECT 1 FROM network_lifecycle l WHERE l.resource='${resource}' AND l.resource_key=${key} AND l.status<>'active'
)`;

export const lifecycleKey = {
  countries: c => c.code ?? c.country,
  states: s => s.country + ":" + s.region,
  cities: c => c.id,
  hubs: h => h.id,
  coverage: p => p.country + ":" + p.pin,
  routes: r => JSON.stringify(r.origin !== undefined
    ? ["pin", r.origin, r.destination, r.service]
    : ["city", r.originCityId, r.destinationCityId ?? r.cityId, r.service])
};

export function openNetworkLifecycle(db) {
  db.exec(`
    CREATE TABLE IF NOT EXISTS network_lifecycle (
      resource TEXT NOT NULL, resource_key TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('active','inactive','deleted')),
      PRIMARY KEY(resource, resource_key)
    );
    CREATE TEMP VIEW active_countries AS SELECT c.* FROM countries c WHERE ${visible("countries", "c.code")};
    CREATE TEMP VIEW active_states AS SELECT s.* FROM states s JOIN active_countries c ON c.code=s.country
      WHERE ${visible("states", stateKey)};
    CREATE TEMP VIEW active_cities AS SELECT c.* FROM cities c JOIN active_states s ON s.country=c.country AND s.region=c.region
      WHERE ${visible("cities", "c.id")};
    CREATE TEMP VIEW active_hubs AS SELECT h.* FROM hubs h JOIN hub_details d ON d.hub_id=h.id
      JOIN active_cities c ON c.id=d.city_id WHERE ${visible("hubs", "h.id")};
    CREATE TEMP VIEW active_hub_details AS SELECT d.* FROM hub_details d JOIN active_hubs h ON h.id=d.hub_id;
    CREATE TEMP VIEW active_coverage AS SELECT p.* FROM delivery_coverage p JOIN active_cities c ON c.id=p.city_id
      WHERE ${visible("coverage", coverageKey)};
    CREATE TEMP VIEW active_city_routes AS SELECT r.* FROM city_routes r
      JOIN active_cities o ON o.id=r.origin_city_id JOIN active_cities d ON d.id=r.destination_city_id
      WHERE r.enabled=1 AND ${visible("routes", cityRouteKey)};
    CREATE TEMP VIEW active_pin_routes AS SELECT r.* FROM shipping_routes r
      JOIN active_cities d ON d.id=r.city_id
      WHERE (r.origin_city_id IS NULL OR EXISTS (SELECT 1 FROM active_cities o WHERE o.id=r.origin_city_id))
      AND (r.service<>'Doorstep delivery'
        OR NOT EXISTS (SELECT 1 FROM delivery_coverage p WHERE p.country=d.country AND p.pin=r.destination_pin)
        OR EXISTS (SELECT 1 FROM active_coverage p WHERE p.country=d.country AND p.pin=r.destination_pin AND p.city_id=d.id))
      AND ${visible("routes", pinRouteKey)};
  `);
  const exists = {
    countries: "SELECT 1 FROM countries WHERE code=?",
    states: `SELECT 1 FROM states s WHERE (${stateKey})=?`,
    cities: "SELECT 1 FROM cities WHERE id=?",
    hubs: "SELECT 1 FROM hubs WHERE id=?",
    coverage: `SELECT 1 FROM delivery_coverage p WHERE (${coverageKey})=?`,
    routes: `SELECT 1 FROM city_routes r WHERE ${cityRouteKey}=?
      UNION ALL SELECT 1 FROM shipping_routes r WHERE ${pinRouteKey}=? LIMIT 1`
  };
  const read = db.prepare("SELECT status FROM network_lifecycle WHERE resource=? AND resource_key=?");
  const write = db.prepare(`INSERT INTO network_lifecycle VALUES (?,?,?) ON CONFLICT(resource, resource_key)
    DO UPDATE SET status=excluded.status`);
  function status(resource, key) { return read.get(resource, key)?.status ?? "active"; }
  return {
    status,
    republishRoute(key) {
      if (status("routes", key) === "deleted") write.run("routes", key, "active");
    },
    records(resource, rows) {
      return rows.map(row => {
        const lifecycleId = lifecycleKey[resource](row);
        return { ...row, lifecycleId, lifecycle: status(resource, lifecycleId) };
      }).filter(row => row.lifecycle !== "deleted");
    },
    change(type, key, next, actor) {
      if (!Object.hasOwn(exists, type)) return false;
      db.exec("BEGIN IMMEDIATE");
      try {
        const previous = status(type, key);
        if (previous === "deleted" || !db.prepare(exists[type]).get(...(type === "routes" ? [key, key] : [key]))) {
          db.exec("ROLLBACK");
          return false;
        }
        const resumed = type === "routes" && next === "active"
          ? db.prepare(`UPDATE city_routes AS r SET enabled=1 WHERE ${cityRouteKey}=? AND enabled=0`).run(key).changes > 0 : false;
        if (previous !== next || resumed) {
          write.run(type, key, next);
          db.prepare("INSERT INTO network_audit (actor_id, resource, resource_key, changed_at, action) VALUES (?,?,?,?,?)")
            .run(actor, type, key, new Date().toISOString(), next);
        }
        db.exec("COMMIT");
        return true;
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
    }
  };
}
