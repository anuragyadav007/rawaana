import express from 'express';
import pg from 'pg';
import pino from 'pino';
import {randomUUID} from 'node:crypto';
import {z} from 'zod';
import {bearer,bookingRequest,quoteRequest} from './schemas.js';
import {errorHandler,problem} from './errors.js';

const env=z.object({DATABASE_URL:z.string().url(),PORT:z.coerce.number().int().default(3000),HOST:z.string().default('127.0.0.1')}).parse(process.env);
const pool=new pg.Pool({connectionString:env.DATABASE_URL});
const log=pino();
const app=express();app.disable('x-powered-by');
app.use((req,res,next)=>{res.locals.requestId=req.get('X-Request-Id')??randomUUID();res.set('X-Request-Id',res.locals.requestId);res.on('finish',()=>log.info({request_id:res.locals.requestId,status:res.statusCode},'request'));next();});
app.use(express.json());
function token(req:express.Request){
  const value=/^Bearer ([^\s]+)$/i.exec(req.get('Authorization')??'')?.[1];
  const parsed=bearer.safeParse(value);
  if(!parsed.success)throw new Error('invalid_session');
  return parsed.data;
}
app.get('/healthz',(_req,res)=>res.json({status:'ok'}));
app.get('/readyz',async(_req,res,next)=>{
  try{
    const {rows:[row]}=await pool.query('SELECT current_user AS role');
    if(row?.role!=='svc_order')throw new Error('database_unavailable');
    res.json({status:'ready'});
  }catch(e){next(e);}
});
app.post('/v1/merchant/quotes',async(req,res,next)=>{
  try{const principal=token(req),spec=quoteRequest.parse(req.body);const {rows:[row]}=await pool.query('SELECT order_billing.create_quote($1,$2::jsonb) AS result',[principal,JSON.stringify(spec)]);res.json(row.result);}
  catch(e){next(e);}
});
app.post('/v1/merchant/shipments',async(req,res,next)=>{
  try{
    const principal=token(req);
    const key=req.get('Idempotency-Key')?.trim();if(!key)return problem(res,'idempotency_key_required');
    const {quote_id,...booking}=bookingRequest.parse(req.body);
    const {rows:[row]}=await pool.query('SELECT order_billing.compose_booking($1,$2,$3,$4::jsonb) AS result',[principal,key,quote_id,JSON.stringify(booking)]);
    res.json(row.result);
  }catch(e){next(e);}
});
app.get('/v1/merchant/shipments/:waybill/tracking',async(req,res,next)=>{
  res.set('Cache-Control','no-store');
  try{
    const principal=token(req);
    const waybill=z.string().min(1).parse(req.params.waybill);
    const query=z.object({piece_id:z.string().uuid().optional()}).strict().parse(req.query);
    const {rows:[resolved]}=await pool.query('SELECT order_billing.resolve_merchant_order_id($1,$2) AS order_id',[principal,waybill]);
    const {rows:[tracking]}=await pool.query('SELECT telemetry.get_tracking_response($1,$2,$3) AS result',[resolved.order_id,query.piece_id??null,principal]);
    res.json(tracking.result);
  }catch(e){next(e);}
});
app.get('/v1/merchant/shipments/:waybill',async(req,res,next)=>{
  try{const principal=token(req),waybill=z.string().min(1).parse(req.params.waybill);const {rows:[row]}=await pool.query('SELECT order_billing.get_merchant_order($1,$2) AS result',[principal,waybill]);res.json(row.result);}
  catch(e){next(e);}
});
app.use((_req,res)=>problem(res,'order_not_found'));
app.use(errorHandler);
const server=app.listen(env.PORT,env.HOST,()=>log.info('Order service listening'));
for(const signal of ['SIGTERM','SIGINT'])process.once(signal,()=>server.close(()=>{void pool.end();}));
