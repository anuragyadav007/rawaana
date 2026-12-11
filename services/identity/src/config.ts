import { z } from 'zod';
import type { Pool } from './db.js';
import { policySchema } from './schemas.js';

const environment=z.object({
  DATABASE_URL:z.string().url(),
  IDENTITY_GATEWAY_TOKEN:z.string().min(32),
  NODE_ENV:z.enum(['production','development','test']).default('production'),
  PORT:z.coerce.number().int().min(1).max(65535).default(3000),
  HOST:z.string().default('127.0.0.1')
});
export const envConfig=() => environment.parse(process.env);
export type Config=z.infer<typeof environment>;
export async function loadPolicy(pool:Pool, mode:Config['NODE_ENV']) {
  let row;
  try {
    const result=await pool.query('SELECT current_user AS role, session_user AS login, identity.login_policy() AS policy');
    row=result.rows[0];
  } catch (err) {
    if (err instanceof Error && err.message.startsWith('required_config_missing:')) throw new Error('config_unavailable');
    throw new Error('database_unavailable');
  }
  const parsed=policySchema.safeParse(row?.policy);
  if (row?.role!=='svc_identity' || row?.login!=='svc_identity' || !parsed.success || (parsed.data.test_mode && mode==='production')) throw new Error('config_unavailable');
  return parsed.data;
}
