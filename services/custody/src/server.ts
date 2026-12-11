import express from 'express';
import pg from 'pg';
import pino from 'pino';
import {randomUUID} from 'node:crypto';
import {z} from 'zod';
import {assignmentRequest,bearer,bindRequest,deviceId,gpsRequest,intakeRequest} from './schemas.js';
import {errorHandler,problem} from './errors.js';

const env=z.object({DATABASE_URL:z.string().url(),PORT:z.coerce.number().int().default(3000),HOST:z.string().default('127.0.0.1')}).parse(process.env);
const pool=new pg.Pool({connectionString:env.DATABASE_URL});
const log=pino();
const app=express();app.disable('x-powered-by');
app.use((req,res,next)=>{res.locals.requestId=req.get('X-Request-Id')??randomUUID();res.set('X-Request-Id',res.locals.requestId);res.on('finish',()=>log.info({request_id:res.locals.requestId,status:res.statusCode},'request'));next();});
app.use(express.json());
function token(req:express.Request){const value=/^Bearer ([^\s]+)$/i.exec(req.get('Authorization')??'')?.[1];const parsed=bearer.safeParse(value);if(!parsed.success)throw new Error('invalid_session');return parsed.data;}
function device(req:express.Request){return deviceId.parse(req.get('X-Device-Id'));}
app.get('/healthz',(_req,res)=>res.json({status:'ok'}));
app.get('/readyz',async(_req,res,next)=>{try{const {rows:[row]}=await pool.query('SELECT current_user AS role');if(row?.role!=='svc_custody')throw new Error('database_unavailable');res.json({status:'ready'});}catch(e){next(e);}});
app.get('/v1/app/rider/assignments',async(req,res,next)=>{try{const {rows:[row]}=await pool.query('SELECT custody.get_rider_assignments($1) AS result',[token(req)]);res.json(row.result);}catch(e){next(e);}});
app.post('/v1/app/rider/scans/bind',async(req,res,next)=>{try{const principal=token(req),body=bindRequest.parse(req.body),id=device(req);const {rows:[row]}=await pool.query('SELECT custody.pickup_bind($1,$2,$3,$4,$5,$6,$7) AS result',[body.barcode_serial,body.order_item_id,body.scan_request_id,id,body.lat,body.lng,principal]);res.status(row.result.replay?200:201).json(row.result);}catch(e){next(e);}});
app.post('/v1/app/rider/gps',async(req,res,next)=>{try{const principal=token(req),body=gpsRequest.parse(req.body);await pool.query('SELECT telemetry.ingest_rider_gps($1,$2,$3,$4)',[body.assignment_id,body.lat,body.lng,principal]);res.status(204).send();}catch(e){next(e);}});
app.post('/v1/app/hub/assignments',async(req,res,next)=>{try{const principal=token(req),body=assignmentRequest.parse(req.body);const {rows:[row]}=await pool.query('SELECT custody.create_assignment($1,$2,$3,$4) AS id',[body.order_item_id,body.rider_user_id,principal,body.reason]);res.status(201).json({assignment_id:row.id});}catch(e){next(e);}});
app.post('/v1/app/hub/scans/intake',async(req,res,next)=>{try{const principal=token(req),body=intakeRequest.parse(req.body),id=device(req);const {rows:[row]}=await pool.query('SELECT custody.scan_hub_intake($1,$2,$3,$4,$5,$6,$7) AS result',[body.barcode_serial,body.hub_id,principal,id,body.device_event_id,body.lat,body.lng]);res.status(row.result.replay?200:201).json(row.result);}catch(e){next(e);}});
app.use((_req,res)=>problem(res,'invalid_request'));
app.use(errorHandler);
const server=app.listen(env.PORT,env.HOST,()=>log.info('Custody service listening'));
for(const signal of ['SIGTERM','SIGINT'])process.once(signal,()=>server.close(()=>{void pool.end();}));
