import {afterAll,beforeAll,describe,expect,it} from 'vitest';
import {createHash,createHmac,randomUUID} from 'node:crypto';
import {Harness} from '../../../identity/test/integration/harness.js';

const h=new Harness();
const otherSecret='ci-other-merchant-secret';
const quoteSpec={origin_country:'IN',destination_country:'IN',origin_postal:'144001',destination_postal:'110006',service_mode:'EXPRESS',currency_code:'INR',chargeable_weight_minor:2500};
const booking=(quote_id:string,payment_mode='WALLET',weight_kg=2.5)=>({quote_id,receiver:{name:'Receiver',phone_e164:'+919876543210',address_text:'Delhi'},pieces:[{weight_kg,print_label:true}],payment_mode});
let quoteId='',orderId='',waybill='',otherMerchant='';
function call(path:string,method='GET',payload?:unknown,key='rk_test_ci',secret=h.secret,idempotencyKey?:string){
  const body=payload===undefined?'':JSON.stringify(payload),timestamp=new Date().toISOString(),nonce=randomUUID();
  const canonical=path;
  const signature=createHmac('sha256',secret).update([method,canonical,timestamp,nonce,createHash('sha256').update(body).digest('hex')].join('\n')).digest('hex');
  return fetch(h.gatewayBase+path,{method,headers:{'X-Rawaana-Key-Id':key,'X-Rawaana-Timestamp':timestamp,'X-Rawaana-Nonce':nonce,'X-Rawaana-Signature':signature,...(payload===undefined?{}:{'Content-Type':'application/json'}),...(idempotencyKey?{'Idempotency-Key':idempotencyKey}:{})},body:method==='GET'?undefined:body});
}
async function error(res:Response,status:number,code:string){expect(res.status).toBe(status);const body=await res.json();expect(body.error_code).toBe(code);expect(res.headers.get('x-request-id')).toBeTruthy();}
describe.sequential('E-series merchant quote and booking through Gateway',()=>{
  beforeAll(async()=>{
    await h.start();
    await h.admin.query("UPDATE identity.users SET phone_e164='+919000009901',phone_verified=true,email='primary@ci.rawaana.in',email_verified=true,kyc_level='VERIFIED' WHERE id=$1",[h.merchantUserId]);
    const {rows:[other]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code,account_type,status,phone_e164) VALUES('RAWAANA_CUSTOMER','IN','BUSINESS','ACTIVE','+919000009902') RETURNING id");
    otherMerchant=other.id;
    await h.admin.query("INSERT INTO identity.merchant_api_keys(key_id,merchant_user_id,key_secret_encrypted,key_secret_digest,status) VALUES('rk_test_other',$1,public.pgp_sym_encrypt($2,(SELECT key_material FROM identity.kms_secrets WHERE secret_id='merchant_api_kek')),public.digest($2::text,'sha256'),'ACTIVE')",[otherMerchant,otherSecret]);
    await h.admin.query("INSERT INTO finance.ledger_accounts(id,name,type,currency_code) VALUES($1,'CI wallet','LIABILITY','INR')",['00000000-0000-0000-0000-00000000e901']);
    await h.admin.query("INSERT INTO finance.merchant_wallets(merchant_id,ledger_account_id,currency_code,balance_minor) VALUES($1,$2,'INR',100000)",[h.merchantUserId,'00000000-0000-0000-0000-00000000e901']);
    await h.admin.query("INSERT INTO finance.ledger_journals(transaction_id,request_fingerprint,reference_type) VALUES($1,'ci-topup','TOPUP')",['00000000-0000-0000-0000-00000000f901']);
    await h.admin.query("INSERT INTO finance.ledger_entries(transaction_id,account_id,amount_minor) VALUES($1,'00000000-0000-0000-0000-00000000e002',100000),($1,$2,-100000)",['00000000-0000-0000-0000-00000000f901','00000000-0000-0000-0000-00000000e901']);
    await h.admin.query("INSERT INTO order_billing.rate_cards(origin_country,destination_country,service_mode,min_weight_minor,max_weight_minor,amount_minor,currency_code,rule_version) VALUES('IN','IN','EXPRESS',0,5000,60000,'INR',1)");
    h.startOrder();h.startGateway();
  },360000);
  afterAll(()=>h.stop(),90000);
  it('E1 creates a governed priced quote',async()=>{
    const res=await call('/v1/merchant/quotes','POST',quoteSpec,undefined,undefined,randomUUID());expect(res.status).toBe(200);
    const body=await res.json();expect(body).toMatchObject({quote_id:expect.any(String),amount_minor:60000,currency_code:'INR'});quoteId=body.quote_id;
  });
  it('E2 rejects a corridor without a rate',async()=>{await error(await call('/v1/merchant/quotes','POST',{...quoteSpec,destination_country:'US'},undefined,undefined,randomUUID()),422,'no_rate_found');});
  it('E3 books and captures from a funded wallet',async()=>{
    const res=await call('/v1/merchant/shipments','POST',booking(quoteId),undefined,undefined,'e3-booking');expect(res.status).toBe(200);
    const body=await res.json();orderId=body.order_id;waybill=body.waybill;
    expect(body).toMatchObject({status:'BOOKED',pieces:[{barcode_serial:expect.any(String),label_url:expect.any(String)}]});
  });
  it('E4 replays the identical booking',async()=>{const res=await call('/v1/merchant/shipments','POST',booking(quoteId),undefined,undefined,'e3-booking');expect(res.status).toBe(200);expect(await res.json()).toMatchObject({order_id:orderId,replay:true});});
  it('E5 rejects a changed body under the same key',async()=>{await error(await call('/v1/merchant/shipments','POST',booking(quoteId,'EXTERNAL_GATEWAY'),undefined,undefined,'e3-booking'),409,'idempotency_conflict');});
  it('E6 rejects an expired quote',async()=>{await h.admin.query("UPDATE order_billing.quotes SET expires_at=now()-interval '1 second' WHERE quote_id=$1",[quoteId]);await error(await call('/v1/merchant/shipments','POST',booking(quoteId),undefined,undefined,randomUUID()),422,'quote_expired');});
  it('E7 rejects heavier pieces than the quote',async()=>{
    const q=await (await call('/v1/merchant/quotes','POST',quoteSpec,undefined,undefined,randomUUID())).json();
    await error(await call('/v1/merchant/shipments','POST',booking(q.quote_id,'WALLET',3),undefined,undefined,randomUUID()),422,'quote_mismatch');
  });
  it('E8 denies another merchant’s quote',async()=>{
    const {rows:[q]}=await h.admin.query("INSERT INTO order_billing.quotes(quote_id,merchant_id,priced_fingerprint,amount_minor,currency_code,rule_version,origin_country,destination_country,origin_postal,destination_postal,service_mode,expires_at,chargeable_weight_minor) VALUES(gen_random_uuid(),$1,order_billing.priced_fingerprint('IN','IN','144001','110006','EXPRESS','INR',1,2500),60000,'INR',1,'IN','IN','144001','110006','EXPRESS',now()+interval '1 hour',2500) RETURNING quote_id",[otherMerchant]);
    await error(await call('/v1/merchant/shipments','POST',booking(q.quote_id),undefined,undefined,randomUUID()),403,'quote_not_owned');
  });
  it('E9 refuses an underfunded wallet',async()=>{const q=await (await call('/v1/merchant/quotes','POST',quoteSpec,undefined,undefined,randomUUID())).json();await error(await call('/v1/merchant/shipments','POST',booking(q.quote_id),undefined,undefined,randomUUID()),402,'insufficient_funds');});
  it('E10 rejects an interactive bearer at the Order Service',async()=>{
    const {rows:[session]}=await h.admin.query("SELECT identity.issue_session($1,'RAWAANA_CUSTOMER','ci',60) AS token",[h.merchantUserId]);
    const res=await fetch(h.orderBase+'/v1/merchant/quotes',{method:'POST',headers:{Authorization:'Bearer '+session.token,'Content-Type':'application/json'},body:JSON.stringify(quoteSpec)});
    await error(res,403,'wrong_auth_method');
  });
  it('E11 rejects an unverified business',async()=>{await error(await call('/v1/merchant/quotes','POST',quoteSpec,'rk_test_other',otherSecret,randomUUID()),403,'not_a_verified_merchant');});
  it('E12 reads own order status and pieces',async()=>{const res=await call('/v1/merchant/shipments/'+waybill);expect(res.status).toBe(200);expect(await res.json()).toMatchObject({order_id:orderId,status:'BOOKED',pieces:[{piece_number:1}]});});
  it('E13 denies another merchant’s order',async()=>{await error(await call('/v1/merchant/shipments/'+waybill,'GET',undefined,'rk_test_other',otherSecret),403,'order_not_owned');});
  it('E14 creates a pending external payment without issuing a label',async()=>{
    const q=await (await call('/v1/merchant/quotes','POST',quoteSpec,undefined,undefined,randomUUID())).json();
    const res=await call('/v1/merchant/shipments','POST',booking(q.quote_id,'EXTERNAL_GATEWAY'),undefined,undefined,randomUUID());expect(res.status).toBe(200);
    const body=await res.json();expect(body).toMatchObject({status:'PENDING_PAYMENT',pieces:[{label_url:null}]});
    expect((await h.admin.query('SELECT count(*)::int AS n FROM order_billing.payment_intents WHERE order_id=$1',[body.order_id])).rows[0].n).toBe(1);
    expect((await h.admin.query("SELECT count(*)::int AS n FROM order_billing.outbox WHERE topic='merchant.payment_intent.create' AND payload->>'order_id'=$1",[body.order_id])).rows[0].n).toBe(1);
  });
});
