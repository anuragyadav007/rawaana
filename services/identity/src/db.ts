import pg from 'pg';

export function openPool(url:string) {
  const pool = new pg.Pool({connectionString:url, connectionTimeoutMillis:5000, application_name:'rawaana-identity'});
  pool.on('error', () => { /* The next readiness probe checks out a fresh connection. */ });
  return pool;
}
export type Pool = pg.Pool;
