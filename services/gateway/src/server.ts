import express from 'express';
import pg from 'pg';
import pino from 'pino';
import {randomUUID} from 'node:crypto';
import {z} from 'zod';
import {bodyHash,canonicalPath} from './canonicalize.js';
import {TokenBucket} from './rateLimit.js';

const env=z.object({DATABASE_URL:z.string().url(),IDENTITY_URL:z.string().url(),ORDER_URL:z.string().url().default('http://order:3000'),CUSTODY_URL:z.string().url().default('http://custody:3000'),IDENTITY_GATEWAY_TOKEN:z.string().min(32),PORT:z.coerce.number().int().default(3100),HOST:z.string().default('127.0.0.1')}).parse(process.env);
const pool=new pg.Pool({connectionString:env.DATABASE_URL});
const log=pino();
const limiter=new TokenBucket();
let limits:{auth:number,merchant:number,default:number}|undefined;
let refreshed=0;
async function policy(){
  if(limits && Date.now()-refreshed<30000)return limits;
  try {
    const result=await pool.query("SELECT current_user AS role,platform.int_value('gateway.rate_limit.auth_otp_per_minute') AS auth,platform.int_value('gateway.rate_limit.merchant_per_minute') AS merchant,platform.int_value('gateway.rate_limit.default_per_minute') AS default");
    if(result.rows[0]?.role!=='svc_gateway')throw Error('wrong_gateway_role');
    limits={auth:Number(result.rows[0].auth),merchant:Number(result.rows[0].merchant),default:Number(result.rows[0].default)};
    refreshed=Date.now();
  } catch {limits={auth:1,merchant:1,default:1};refreshed=Date.now();}
  return limits;
}
const app=express();app.disable('x-powered-by');
app.use((req,res,next)=>{const id=randomUUID();res.locals.id=id;res.set('X-Request-Id',id);res.set('Cache-Control','no-store');res.on('finish',()=>log.info({request_id:id,status:res.statusCode},'request'));next();});
function error(res:express.Response,status:number,code:string){res.status(status).type('application/problem+json').json({type:'about:blank',title:code.replaceAll('_',' '),status,error_code:code,request_id:res.locals.id});}
app.get('/healthz',(_req,res)=>res.json({status:'ok'}));
app.get('/readyz',async(_req,res)=>{await policy();res.json({status:'ready'});});
const routes:Record<string,readonly string[]>={
 'POST /v1/auth/otp/request':['identity','auth'], 'POST /v1/auth/otp/verify':['identity','auth'],
 'GET /v1/auth/session':['identity','default'], 'POST /v1/auth/session/revoke':['identity','default'],
 'GET /v1/merchant/whoami':['identity','merchant'],
 'POST /v1/merchant/quotes':['order','merchant'],
 'POST /v1/merchant/shipments':['order','merchant'],
 'GET /v1/app/rider/assignments':['custody','default'],
 'POST /v1/app/rider/scans/bind':['custody','default'],
 'POST /v1/app/rider/gps':['custody','default'],
 'POST /v1/app/hub/assignments':['custody','default'],
 'POST /v1/app/hub/scans/intake':['custody','default']
};
app.use(async(req,res)=>{
  const path=req.originalUrl.split('?')[0];
  const merchant=path.startsWith('/v1/merchant/');
  if(merchant && ['POST','PUT','PATCH','DELETE'].includes(req.method) && !req.get('Idempotency-Key')?.trim())return error(res,400,'idempotency_key_required');
  const route=routes[req.method+' '+path]??(req.method==='GET' && /^\/v1\/merchant\/shipments\/[^/]+(?:\/tracking)?$/.test(path)?['order','merchant']:undefined);
  if(!route)return error(res,404,'route_not_found');
  const headers=new Headers();
  for(const [key,value] of Object.entries(req.headers))if(value && !['host','connection','content-length','transfer-encoding','x-request-id','x-service-token','x-rawaana-key-id','x-rawaana-timestamp','x-rawaana-nonce','x-rawaana-signature','x-rawaana-merchant-id','x-app-client-id'].includes(key))headers.set(key,Array.isArray(value)?value.join(','):value);
  headers.set('X-Request-Id',res.locals.id);
  const source=req.ip??req.socket.remoteAddress??'unknown';
  const config=await policy();
  if(!merchant){
    const rate=limiter.consume('ip:'+source,route[1]==='auth'?config.auth:config.default);
    if(!rate.allowed){res.set('Retry-After',String(rate.retryAfter));return error(res,429,'rate_limited');}
  }
  let body=Buffer.alloc(0);
  try {const chunks:Buffer[]=[];for await(const chunk of req)chunks.push(Buffer.from(chunk));body=Buffer.concat(chunks);}
  catch{return error(res,400,'invalid_body');}
  if(merchant){
    const names=['X-Rawaana-Key-Id','X-Rawaana-Timestamp','X-Rawaana-Nonce','X-Rawaana-Signature'];
    if(names.some(name=>!req.get(name)))return error(res,401,'missing_merchant_credentials');
    let auth:Response;
    try {auth=await fetch(new URL('/v1/merchant/authenticate',env.IDENTITY_URL),{method:'POST',headers:{'content-type':'application/json','X-Service-Token':env.IDENTITY_GATEWAY_TOKEN,'X-Request-Id':res.locals.id},body:JSON.stringify({key_id:req.get(names[0]),method:req.method.toUpperCase(),canonical_path:canonicalPath(req.originalUrl),timestamp:req.get(names[1]),nonce:req.get(names[2]),signature:req.get(names[3]),body_sha256:bodyHash(body)})});}
    catch{return error(res,503,'auth_service_unavailable');}
    if(!auth.ok){res.status(auth.status).type(auth.headers.get('content-type')??'application/problem+json');return res.send(Buffer.from(await auth.arrayBuffer()));}
    const principal=z.object({session_token:z.string().uuid(),merchant_user_id:z.string().uuid()}).parse(await auth.json());
    const rate=limiter.consume('merchant:'+principal.merchant_user_id,config.merchant);
    if(!rate.allowed){res.set('Retry-After',String(rate.retryAfter));return error(res,429,'rate_limited');}
    headers.set('Authorization','Bearer '+principal.session_token);headers.set('X-Rawaana-Merchant-Id',principal.merchant_user_id);headers.set('X-App-Client-ID','RAWAANA_MERCHANT');
  }
  let upstream:Response;
  try {upstream=await fetch(new URL(req.originalUrl,route[0]==='order'?env.ORDER_URL:route[0]==='custody'?env.CUSTODY_URL:env.IDENTITY_URL),{method:req.method,headers,body:['GET','HEAD'].includes(req.method)?undefined:body});}
  catch{return error(res,503,'upstream_unavailable');}
  res.status(upstream.status);upstream.headers.forEach((value,key)=>{if(!['transfer-encoding','connection','content-length','x-request-id'].includes(key))res.set(key,value);});
  res.send(Buffer.from(await upstream.arrayBuffer()));
});
app.use((err:unknown,_req:express.Request,res:express.Response,_next:express.NextFunction)=>{log.error({request_id:res.locals.id},'gateway error');error(res,500,'gateway_error');});
const server=app.listen(env.PORT,env.HOST,()=>log.info('Gateway listening'));
for(const signal of ['SIGTERM','SIGINT'])process.once(signal,()=>server.close(()=>{void pool.end();}));
