import {afterAll,beforeAll,describe,expect,it} from 'vitest';
import {createHash,createHmac,randomUUID} from 'node:crypto';
import {Harness} from '../../../identity/test/integration/harness.js';

const h=new Harness();
const sha=(value:string)=>createHash('sha256').update(value).digest('hex');
const request=(path:string,method='GET',body?:string,options:Record<string,string>={})=>fetch(h.gatewayBase+path,{method,headers:options,body});
function merchant(path='/v1/merchant/whoami?b=2&a=1',method='GET',body?:string,nonce=randomUUID(),timestamp=new Date().toISOString()) {
  const canonical=path.includes('?')?path.slice(0,path.indexOf('?'))+'?a=1&b=2':path;
  const signature=createHmac('sha256',h.secret).update([method,canonical,timestamp,nonce,sha(body??'')].join('\n')).digest('hex');
  return request(path,method,body,{'X-Rawaana-Key-Id':'rk_test_ci','X-Rawaana-Timestamp':timestamp,'X-Rawaana-Nonce':nonce,'X-Rawaana-Signature':signature});
}
async function code(res:Response,status:number,expected:string){expect(res.status).toBe(status);const body=await res.json();expect(body.error_code??body.code).toBe(expected);}

describe.sequential('Gateway on live Identity and PostGIS',()=>{
  beforeAll(async()=>{await h.start();h.startGateway();},360000);
  afterAll(()=>h.stop(),90000);
  it('C1 and D22 authenticate a sorted-query merchant request',async()=>{
    const res=await merchant();expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({account_type:'BUSINESS',merchant_user_id:expect.any(String)});
  });
  it('C2 rejects an invalid signature',async()=>{
    const time=new Date().toISOString();
    await code(await request('/v1/merchant/whoami','GET',undefined,{'X-Rawaana-Key-Id':'rk_test_ci','X-Rawaana-Timestamp':time,'X-Rawaana-Nonce':randomUUID(),'X-Rawaana-Signature':'bad'}),401,'invalid_signature');
  });
  it('C3 rejects a replayed nonce',async()=>{
    const nonce=randomUUID(),time=new Date().toISOString();
    expect((await merchant('/v1/merchant/whoami','GET',undefined,nonce,time)).status).toBe(200);
    await code(await merchant('/v1/merchant/whoami','GET',undefined,nonce,time),401,'replay_detected');
  });
  it('C4 rejects stale timestamps',async()=>{await code(await merchant('/v1/merchant/whoami','GET',undefined,randomUUID(),new Date(0).toISOString()),401,'stale_timestamp');});
  it('C5 requires idempotency on merchant mutations',async()=>{await code(await merchant('/v1/merchant/whoami','POST','{}'),400,'idempotency_key_required');});
  it('C6 relays OTP request and verification',async()=>{
    const phone='+919876501301';
    const issue=await request('/v1/auth/otp/request','POST',JSON.stringify({app_client_id:'RAWAANA_CUSTOMER',phone_e164:phone}),{'Content-Type':'application/json'});
    expect(issue.status).toBe(200);const challenge=await issue.json();expect(challenge).not.toHaveProperty('otp_plaintext');
    const {rows:[outbox]}=await h.admin.query("SELECT payload->>'otp' AS otp FROM identity.comms_outbox WHERE otp_id=$1",[challenge.otp_id]);
    const verified=await request('/v1/auth/otp/verify','POST',JSON.stringify({app_client_id:'RAWAANA_CUSTOMER',phone_e164:phone,otp:outbox.otp,device_id:'gateway-test'}),{'Content-Type':'application/json'});
    expect(verified.status).toBe(200);expect(await verified.json()).toMatchObject({session_token:expect.any(String)});
  });
  it('C9 forwards bearer validation to Identity',async()=>{expect((await request('/v1/auth/session')).status).toBe(401);});
  it('C7 enforces governed auth rate limits with Retry-After',async()=>{
    await h.admin.query("UPDATE platform.config_versions SET value='1' WHERE config_key='gateway.rate_limit.auth_otp_per_minute'");
    h.restartGateway();
    const first=await request('/v1/auth/otp/request','POST','{}',{'Content-Type':'application/json'});
    expect(first.status).toBe(400);
    const second=await request('/v1/auth/otp/request','POST','{}',{'Content-Type':'application/json'});
    await code(second,429,'rate_limited');expect(Number(second.headers.get('Retry-After'))).toBeGreaterThan(0);
  });
  it('C8 returns a request ID for success and errors',async()=>{
    const success=await request('/healthz');const failure=await request('/missing');
    expect(success.headers.get('X-Request-Id')).toMatch(/^[0-9a-f-]{36}$/);
    expect(failure.headers.get('X-Request-Id')).toMatch(/^[0-9a-f-]{36}$/);
  });
  it('C10 does not route the private HMAC endpoint',async()=>{await code(await request('/v1/merchant/authenticate','POST','{}',{'Idempotency-Key':randomUUID()}),404,'route_not_found');});
  it('C11 denies excess traffic when governed config is missing',async()=>{
    await h.admin.query("DELETE FROM platform.config_versions WHERE config_key='gateway.rate_limit.default_per_minute'");
    h.restartGateway();
    const first=await request('/v1/auth/session');expect(first.status).toBe(401);
    await code(await request('/v1/auth/session'),429,'rate_limited');
  });
});
