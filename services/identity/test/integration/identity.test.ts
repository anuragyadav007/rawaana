import {beforeAll,afterAll,describe,expect,it} from 'vitest';
import {createHash,createHmac,randomUUID} from 'node:crypto';
import {Harness} from './harness.js';

const h=new Harness();
const customer='RAWAANA_CUSTOMER', hub='RAWAANA_HUB';
const phone=(n:number)=>'+9198765'+String(n).padStart(5,'0');
const post=(path:string,body:unknown,headers:Record<string,string>={})=>fetch(h.base+path,{
  method:'POST',headers:{'Content-Type':'application/json',...headers},body:JSON.stringify(body)});
const request=(n:number,app=customer)=>post('/v1/auth/otp/request',{app_client_id:app,phone_e164:phone(n)});
const verify=(n:number,otp:string,app=customer)=>post('/v1/auth/otp/verify',{app_client_id:app,phone_e164:phone(n),otp,device_id:'ci-test'});
const introspect=(token:string)=>fetch(h.base+'/v1/auth/session',{headers:{Authorization:'Bearer '+token}});
async function issue(n:number,app=customer) {
  const res=await request(n,app);
  expect(res.status).toBe(200);
  const body=await res.json();
  const {rows:[delivery]}=await h.admin.query("SELECT payload->>'otp' AS otp FROM identity.comms_outbox WHERE otp_id=$1 AND phone_e164=$2",[body.otp_id,phone(n)]);
  expect(delivery.otp).toMatch(/^\d{6}$/);
  return {body,otp:delivery.otp as string};
}
async function error(res:Response,status:number,code:string) {
  expect(res.status).toBe(status);
  expect(res.headers.get('content-type')).toContain('application/problem+json');
  expect(await res.json()).toMatchObject({code,request_id:res.headers.get('x-request-id')});
}
function signed(timestamp=new Date().toISOString()) {
  const req={key_id:'rk_test_ci',method:'POST',canonical_path:'/shipments?a=1',timestamp,nonce:randomUUID(),
    body_sha256:createHash('sha256').update('{}').digest('hex'),signature:''};
  req.signature=createHmac('sha256',h.secret).update([req.method,req.canonical_path,timestamp,req.nonce,req.body_sha256].join('\n')).digest('hex');
  return req;
}
const merchant=(r:ReturnType<typeof signed>)=>post('/v1/merchant/authenticate',r,{'X-Service-Token':h.credential});
async function newSession(n:number) {
  const {otp}=await issue(n);
  const res=await verify(n,otp);
  expect(res.status).toBe(200);
  return res.json();
}
describe.sequential('HTTP Identity on PostGIS',()=>{
  beforeAll(()=>h.start(),300000);
  afterAll(()=>h.stop(),60000);
  it('D1 queues exactly one customer challenge without exposing the code',async()=>{
    const {body}=await issue(1);
    expect(body).toEqual({otp_id:expect.any(String),expires_in_seconds:300,delivery:'outbox'});
  });
  it('D2 serializes concurrent requests in the cooldown window',async()=>{
    const results=await Promise.all([request(2),request(2)]);
    expect(results.map(r=>r.status).sort()).toEqual([200,409]);
    await error(results.find(r=>r.status===409)!,409,'otp_cooldown');
  });
  it('D3 creates the verified customer and issues a single interactive session',async()=>{
    const {otp}=await issue(3);
    const results=await Promise.all([verify(3,otp),verify(3,otp)]);
    expect(results.map(r=>r.status).sort()).toEqual([200,401]);
    const session=await results.find(r=>r.status===200)!.json();
    expect(session).toMatchObject({app_client_id:customer,expires_at:expect.stringMatching(/Z$/)});
    expect((await h.admin.query('SELECT phone_verified FROM identity.users WHERE id=$1 AND phone_e164=$2',[session.user_id,phone(3)])).rows).toEqual([{phone_verified:true}]);
  });
  it('D4 commits a failed attempt before returning 401',async()=>{
    const {body,otp}=await issue(4);
    await error(await verify(4,otp==='000000'?'999999':'000000'),401,'INVALID_OTP');
    expect((await h.admin.query('SELECT attempt_count FROM identity.login_otps WHERE id=$1',[body.otp_id])).rows[0].attempt_count).toBe(1);
  });
  it('D5 locks even the correct code after the attempt budget is spent',async()=>{
    const {otp}=await issue(5);
    for(let i=0;i<5;i++) await error(await verify(5,otp==='000000'?'999999':'000000'),401,'INVALID_OTP');
    await error(await verify(5,otp),401,'OTP_LOCKED');
  });
  it('D6 rejects an expired challenge',async()=>{
    const {otp,body}=await issue(6);
    await h.admin.query("UPDATE identity.login_otps SET issued_at=now()-interval '10 minutes',expires_at=now()-interval '1 minute' WHERE id=$1",[body.otp_id]);
    await error(await verify(6,otp),401,'OTP_EXPIRED');
  });
  it('D7 refuses self signup in the hub partition',async()=>{
    const {otp}=await issue(7,hub);
    await error(await verify(7,otp,hub),403,'SIGNUP_NOT_ALLOWED');
  });
  it.each([[8,'ACTIVE',200],[9,'BLOCKED',403]] as const)('D%i applies provisioned account status',async(n,status,http)=>{
    const {rows:[actor]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code,phone_e164,status) VALUES($1,'IN',$2,$3) RETURNING id",[hub,phone(n),status]);
    const {otp}=await issue(n,hub);
    const res=await verify(n,otp,hub);
    if(http===403) await error(res,403,'ACCOUNT_NOT_ACTIVE');
    else {expect(res.status).toBe(200); expect(await res.json()).toMatchObject({user_id:actor.id,app_client_id:hub});}
  });
  it('D10 introspects an interactive session',async()=>{
    const s=await newSession(10);
    const res=await introspect(s.session_token);
    expect(res.status).toBe(200);expect(await res.json()).toMatchObject({user_id:s.user_id,auth_method:'INTERACTIVE'});
  });
  it('D11 introspects a merchant session',async()=>{
    const s=await (await merchant(signed())).json();
    const res=await introspect(s.session_token);
    expect(res.status).toBe(200);expect(await res.json()).toMatchObject({user_id:s.merchant_user_id,auth_method:'MERCHANT_API'});
  });
  it('D12 revokes a bearer session',async()=>{
    const s=await newSession(12);
    expect((await post('/v1/auth/session/revoke',{}, {Authorization:'Bearer '+s.session_token})).status).toBe(204);
    await error(await introspect(s.session_token),401,'invalid_session');
  });
  it('D13 authenticates the gateway and verifies the merchant signature',async()=>{
    const r=signed();
    await error(await post('/v1/merchant/authenticate',r),403,'gateway_only');
    const res=await merchant(r);
    expect(res.status).toBe(200);expect(await res.json()).toEqual({session_token:expect.any(String),merchant_user_id:expect.any(String)});
  });
  it('D14 rejects invalid HMAC',async()=>{await error(await merchant({...signed(),signature:'invalid'}),401,'invalid_signature');});
  it('D15 rejects a replayed nonce',async()=>{const r=signed();expect((await merchant(r)).status).toBe(200);await error(await merchant(r),401,'replay_detected');});
  it('D16 rejects stale timestamps',async()=>{await error(await merchant(signed(new Date(0).toISOString())),401,'stale_timestamp');});
  it('D22 returns merchant profile only for MERCHANT_API sessions',async()=>{
    const interactive=await newSession(122);
    await error(await fetch(h.base+'/v1/merchant/whoami',{headers:{Authorization:'Bearer '+interactive.session_token}}),403,'wrong_auth_method');
    const authenticated=await (await merchant(signed())).json();
    const profile=await fetch(h.base+'/v1/merchant/whoami',{headers:{Authorization:'Bearer '+authenticated.session_token}});
    expect(profile.status).toBe(200);
    expect(await profile.json()).toMatchObject({merchant_user_id:authenticated.merchant_user_id,account_type:'BUSINESS'});
  });
  it('D19 refuses production boot when OTP test mode is enabled',async()=>{
    const {body}=await issue(17);
    await h.admin.query("UPDATE platform.config_versions SET value='1' WHERE config_key='otp.test_mode'");
    try {
      let refusal='';
      try {h.compose('run','--rm','--no-deps','identity');}
      catch (e) {refusal=String((e as {stdout?:string}).stdout);}
      expect(refusal).toContain('Identity startup failed');
      await error(await request(117),503,'config_unavailable');
    } finally {await h.admin.query("UPDATE platform.config_versions SET value='0' WHERE config_key='otp.test_mode'");}
  },120000);
  it('D20 omits OTP plaintext from production responses',async()=>{
    const {body}=await issue(120);
    expect(body).toEqual({otp_id:expect.any(String),expires_in_seconds:300,delivery:'outbox'});
    expect(JSON.stringify(body)).not.toContain('otp_plaintext');
  });
  it('D21 excludes the exact OTP from structured logs after issue and verify',async()=>{
    await h.admin.query("UPDATE platform.config_versions SET value='1' WHERE config_key='otp.test_mode'");
    try {
      h.restart('test');
      const allowed=await issue(118);
      expect(allowed.body.otp_plaintext).toBe(allowed.otp);
      const trace=await verify(118,allowed.otp);
      expect(trace.status).toBe(200);
      const requestId=trace.headers.get('x-request-id');
      const entries=h.compose('logs','--no-log-prefix','identity').split('\n')
        .filter(line=>line.startsWith('{')).map(line=>JSON.parse(line));
      expect(entries.some(entry=>entry.request_id===requestId)).toBe(true);
      const logs=h.compose('logs','--no-log-prefix','identity');
      expect(logs).not.toContain(allowed.otp);
      for(const entry of entries.filter(entry=>entry.msg==='request')) {
        expect(Object.keys(entry).sort()).toEqual(['hostname','level','msg','pid','request_id','status','time']);
      }
    } finally {
      await h.admin.query("UPDATE platform.config_versions SET value='0' WHERE config_key='otp.test_mode'");
      h.restart('production');
    }
  },120000);
  it('enforces the additional per-phone service limit',async()=>{
    await h.admin.query("UPDATE platform.config_versions SET value='1' WHERE config_key='otp.issue_rate_limit'");
    try {expect((await request(119)).status).toBe(200);await error(await request(119,hub),429,'rate_limited');}
    finally {await h.admin.query("UPDATE platform.config_versions SET value='10' WHERE config_key='otp.issue_rate_limit'");}
  });
  it('D18 fails closed when required configuration is missing',async()=>{
    await h.admin.query("DELETE FROM platform.config_versions WHERE config_key='otp.login_ttl_seconds'");
    await error(await fetch(h.base+'/readyz'),503,'config_unavailable');
    await error(await request(18),503,'config_unavailable');
    expect((await fetch(h.base+'/healthz')).status).toBe(200);
  });
});
