import { Router } from 'express';
import { loginSchemas, uuid, type Policy } from '../schemas.js';
import type { Identity } from '../services/identity.js';

function bearer(header:string|undefined) {
  const token=uuid.safeParse(/^Bearer ([^\s]+)$/i.exec(header ?? '')?.[1]);
  if (!token.success) throw new Error('invalid_session');
  return token.data;
}
export function authRoutes(db:Identity, load:()=>Promise<Policy>) {
  const routes=Router();
  routes.use(async(_req,res,next)=>{res.locals.policy=await load(); next();});
  routes.post('/otp/request',async(req,res)=>{
    const policy:Policy=res.locals.policy;
    const data=loginSchemas(policy).request.parse(req.body);
    res.json(await db.issue(data.app_client_id,data.phone_e164,policy.test_mode));
  });
  routes.post('/otp/verify',async(req,res)=>{
    const data=loginSchemas(res.locals.policy).verify.parse(req.body);
    res.json(await db.verify(data.app_client_id,data.phone_e164,data.otp,data.device_id));
  });
  routes.get('/session',async(req,res)=>{res.json(await db.session(bearer(req.get('Authorization'))));});
  routes.post('/session/revoke',async(req,res)=>{
    await db.revoke(bearer(req.get('Authorization')));
    res.sendStatus(204);
  });
  return routes;
}
