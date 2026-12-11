import { createHash, timingSafeEqual } from 'node:crypto';
import { Router } from 'express';
import type { Identity } from '../services/identity.js';
import { merchantRequest, type Policy } from '../schemas.js';

const fingerprint=(value:string)=>createHash('sha256').update(value).digest();
export function merchantRoutes(db:Identity, gatewayToken:string, load:()=>Promise<Policy>) {
  const expected=fingerprint(gatewayToken);
  const routes=Router();
  routes.post('/authenticate',async(req,res)=>{
    if (!timingSafeEqual(expected,fingerprint(req.get('X-Service-Token') ?? ''))) throw new Error('gateway_only');
    await load();
    res.json(await db.merchant(merchantRequest.parse(req.body)));
  });
  return routes;
}
