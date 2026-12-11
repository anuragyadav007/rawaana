import { createHash, timingSafeEqual } from 'node:crypto';
import { Router } from 'express';
import type { Identity } from '../services/identity.js';
import { merchantRequest, type Policy } from '../schemas.js';
import { z } from 'zod';

const fingerprint=(value:string)=>createHash('sha256').update(value).digest();
export function merchantRoutes(db:Identity, gatewayToken:string, load:()=>Promise<Policy>) {
  const expected=fingerprint(gatewayToken);
  const routes=Router();
  routes.post('/authenticate',async(req,res)=>{
    if (!timingSafeEqual(expected,fingerprint(req.get('X-Service-Token') ?? ''))) throw new Error('gateway_only');
    await load();
    res.json(await db.merchant(merchantRequest.parse(req.body)));
  });
  routes.get('/whoami',async(req,res)=>{
    const bearer=/^Bearer ([^\s]+)$/i.exec(req.get('Authorization') ?? '')?.[1];
    const token=z.string().uuid().safeParse(bearer);
    if (!token.success) throw new Error('invalid_session');
    res.json(await db.merchantProfile(token.data));
  });
  return routes;
}
