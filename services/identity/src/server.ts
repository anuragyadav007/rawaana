import express from 'express';
import { randomUUID } from 'node:crypto';
import pino from 'pino';
import { envConfig, loadPolicy } from './config.js';
import { openPool } from './db.js';
import { errorHandler } from './errors.js';
import { Identity } from './services/identity.js';
import { authRoutes } from './routes/auth.js';
import { merchantRoutes } from './routes/merchant.js';

const log=pino();
async function start() {
  const env=envConfig();
  const pool=openPool(env.DATABASE_URL);
  const policy=()=>loadPolicy(pool,env.NODE_ENV);
  try { await policy(); } catch(err) { await pool.end(); throw err; }
  const app=express();
  app.disable('x-powered-by');
  app.use((_req,res,next)=>{
    const requestId=randomUUID();
    res.locals.requestId=requestId;
    res.set('X-Request-Id',requestId).set('Cache-Control','no-store');
    // Allowlist log fields. Request bodies, URLs, headers and responses can carry credentials.
    res.on('finish',()=>log.info({request_id:requestId,status:res.statusCode},'request'));
    next();
  });
  const db=new Identity(pool);
  app.get('/healthz',(_req,res)=>{res.json({status:'ok'});});
  app.get('/readyz',async(_req,res)=>{await policy(); res.json({status:'ready'});});
  app.use(express.json());
  app.use('/v1/auth',authRoutes(db,policy));
  app.use('/v1/merchant',merchantRoutes(db,env.IDENTITY_GATEWAY_TOKEN,policy));
  app.use(errorHandler);
  const server=app.listen(env.PORT,env.HOST,()=>log.info('Identity listening'));
  const stop=()=>server.close(()=>{void pool.end();});
  process.once('SIGTERM',stop);
  process.once('SIGINT',stop);
}
start().catch(()=>{log.error('Identity startup failed. Check database role, governed configuration and environment.');process.exitCode=1;});
