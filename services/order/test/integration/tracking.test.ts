import {afterAll,beforeAll,describe,expect,it} from 'vitest';
import {createHash,createHmac,randomUUID} from 'node:crypto';
import {Harness} from '../../../identity/test/integration/harness.js';

const h=new Harness();
const otherSecret='ci-tracking-other-secret';
const quoteSpec={origin_country:'IN',destination_country:'IN',origin_postal:'144001',destination_postal:'110006',service_mode:'EXPRESS',currency_code:'INR',chargeable_weight_minor:2500};
let m2='',rider='',standard:{id:string,waybill:string,piece:string};
const fixtures=new Map<string,{id:string,waybill:string,pieces:string[]}>();
function signed(path:string,method='GET',payload?:unknown,key='rk_test_ci',secret=h.secret,idempotency?:string){
  const body=payload===undefined?'':JSON.stringify(payload),timestamp=new Date().toISOString(),nonce=randomUUID();
  const digest=createHash('sha256').update(body).digest('hex');
  const signature=createHmac('sha256',secret).update([method,path,timestamp,nonce,digest].join('\n')).digest('hex');
  return fetch(h.gatewayBase+path,{method,headers:{'X-Rawaana-Key-Id':key,'X-Rawaana-Timestamp':timestamp,'X-Rawaana-Nonce':nonce,'X-Rawaana-Signature':signature,...(payload===undefined?{}:{'Content-Type':'application/json'}),...(idempotency?{'Idempotency-Key':idempotency}:{})},body:method==='GET'?undefined:body});
}
const track=(waybill:string,piece?:string,key?:string,secret?:string)=>signed('/v1/merchant/shipments/'+waybill+'/tracking'+(piece?'?piece_id='+piece:''),'GET',undefined,key,secret);
async function failure(res:Response,status:number,code:string){expect(res.status).toBe(status);const body=await res.json();expect(body.error_code).toBe(code);return body;}
async function seedOrder(name:string,merchant:string,tier='STANDARD',pieces=1){
  const waybill='RW-F-'+name;
  const {rows:[order]}=await h.admin.query("INSERT INTO custody.orders(waybill_number,app_client_id,sender_user_id,merchant_business_id,receiver_phone_e164,receiver_phone_at_booking,sensitivity_tier,service_mode,origin_country,destination_country,status) VALUES($1,'RAWAANA_CUSTOMER',$2,$2,'+919876543210','+919876543210',$3,'EXPRESS','IN','IN','BOOKED') RETURNING id",[waybill,merchant,tier]);
  const ids:string[]=[];
  for(let n=1;n<=pieces;n++){
    const {rows:[piece]}=await h.admin.query("INSERT INTO custody.order_items(order_id,piece_number,total_pieces,status) VALUES($1,$2,$3,'BOOKED') RETURNING id",[order.id,n,pieces]);ids.push(piece.id);
  }
  const value={id:order.id,waybill,pieces:ids};fixtures.set(name,value);return value;
}
describe.sequential('F-series merchant tracking privacy',()=>{
  beforeAll(async()=>{
    await h.start();
    await h.admin.query("UPDATE identity.users SET phone_e164='+919000009941',phone_verified=true,email='tracking-m1@ci.rawaana.in',email_verified=true,kyc_level='VERIFIED' WHERE id=$1",[h.merchantUserId]);
    const {rows:[second]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code,account_type,status,phone_e164,phone_verified,email,email_verified,kyc_level) VALUES('RAWAANA_CUSTOMER','IN','BUSINESS','ACTIVE','+919000009942',true,'tracking-m2@ci.rawaana.in',true,'VERIFIED') RETURNING id");m2=second.id;
    await h.admin.query("INSERT INTO identity.merchant_api_keys(key_id,merchant_user_id,key_secret_encrypted,key_secret_digest,status) VALUES('rk_test_tracking_m2',$1,public.pgp_sym_encrypt($2,(SELECT key_material FROM identity.kms_secrets WHERE secret_id='merchant_api_kek')),public.digest($2::text,'sha256'),'ACTIVE')",[m2,otherSecret]);
    const {rows:[r]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code) VALUES('RAWAANA_RIDER','IN') RETURNING id");rider=r.id;
    await h.admin.query("INSERT INTO finance.ledger_accounts(id,name,type,currency_code) VALUES('00000000-0000-0000-0000-00000000e941','Tracking wallet','LIABILITY','INR')");
    await h.admin.query("INSERT INTO finance.merchant_wallets(merchant_id,ledger_account_id,currency_code,balance_minor) VALUES($1,'00000000-0000-0000-0000-00000000e941','INR',1000000)",[h.merchantUserId]);
    await h.admin.query("INSERT INTO finance.ledger_journals(transaction_id,request_fingerprint,reference_type) VALUES('00000000-0000-0000-0000-00000000f941','tracking-topup','TOPUP')");
    await h.admin.query("INSERT INTO finance.ledger_entries(transaction_id,account_id,amount_minor) VALUES('00000000-0000-0000-0000-00000000f941','00000000-0000-0000-0000-00000000e002',1000000),('00000000-0000-0000-0000-00000000f941','00000000-0000-0000-0000-00000000e941',-1000000)");
    await h.admin.query("INSERT INTO order_billing.rate_cards(origin_country,destination_country,service_mode,min_weight_minor,max_weight_minor,amount_minor,currency_code,rule_version) VALUES('IN','IN','EXPRESS',0,5000,60000,'INR',1)");
    h.startOrder();h.startGateway();
    const quote=await (await signed('/v1/merchant/quotes','POST',quoteSpec,undefined,undefined,randomUUID())).json();
    const booked=await signed('/v1/merchant/shipments','POST',{quote_id:quote.quote_id,receiver:{name:'Receiver',phone_e164:'+919876543210'},pieces:[{weight_kg:2.5,print_label:false}],payment_mode:'WALLET'},undefined,undefined,randomUUID());
    expect(booked.status).toBe(200);const created=await booked.json();standard={id:created.order_id,waybill:created.waybill,piece:created.pieces[0].piece_id};
    await h.admin.query("INSERT INTO custody.custody_events(order_item_id,event_type,actor_user_id,device_event_id,location_lat,location_lng,occurred_at,prev_holder,next_holder) VALUES($1,'SCAN_BIND',$2,$3,31.3260,75.5762,now(),'RIDER','HUB')",[standard.piece,rider,randomUUID()]);
    await seedOrder('M2',m2);await seedOrder('SENSITIVE',h.merchantUserId,'SENSITIVE');await seedOrder('HIGH_VALUE',h.merchantUserId,'HIGH_VALUE');await seedOrder('MULTI',h.merchantUserId,'STANDARD',2);await seedOrder('NO_OBS',h.merchantUserId);
  },360000);
  afterAll(()=>h.stop(),90000);
  it('F1 returns a displaced point for an owned STANDARD wallet booking',async()=>{
    const res=await track(standard.waybill);expect(res.status).toBe(200);
    const body=await res.json();expect(body).toMatchObject({waybill:standard.waybill,tier:'FUZZED',current_location:{lat:expect.any(Number),lng:expect.any(Number),fuzzed_radius_meters:expect.any(Number),observed_at:expect.any(String)}});
  });
  it('F2 denies another merchant’s waybill without leaking shipment data',async()=>{
    const body=await failure(await track(fixtures.get('M2')!.waybill),403,'order_not_owned');
    expect(JSON.stringify(body)).not.toContain(fixtures.get('M2')!.waybill);
  });
  it('F3 hides SENSITIVE location and ETA',async()=>{const res=await track(fixtures.get('SENSITIVE')!.waybill);expect(res.status).toBe(200);expect(await res.json()).toMatchObject({tier:'HIDDEN',current_location:null,eta_utc:null});});
  it('F4 hides HIGH_VALUE location from the merchant',async()=>{const res=await track(fixtures.get('HIGH_VALUE')!.waybill);expect(res.status).toBe(200);expect(await res.json()).toMatchObject({tier:'HIDDEN',current_location:null});});
  it('F5 rejects INTERACTIVE credentials on the merchant endpoint',async()=>{
    const {rows:[session]}=await h.admin.query("SELECT identity.issue_session($1,'RAWAANA_CUSTOMER','ci',60) AS token",[h.merchantUserId]);
    const res=await fetch(h.orderBase+'/v1/merchant/shipments/'+standard.waybill+'/tracking',{headers:{Authorization:'Bearer '+session.token}});
    await failure(res,403,'wrong_auth_method');
  });
  it('F6 enforces ownership inside telemetry even if the resolver is bypassed',async()=>{
    const timestamp=new Date().toISOString(),nonce=randomUUID(),empty=createHash('sha256').update('').digest('hex');
    const signature=createHmac('sha256',h.secret).update(['GET','/f6',timestamp,nonce,empty].join('\n')).digest('hex');
    const {rows:[session]}=await h.admin.query("SELECT * FROM identity.authenticate_merchant_api('rk_test_ci','GET','/f6',$1,$2,$3,$4)",[timestamp,nonce,empty,signature]);
    await expect(h.admin.query('SELECT telemetry.get_tracking_response($1,NULL,$2)',[fixtures.get('M2')!.id,session.session_token])).rejects.toThrow(/unauthorized_tracking_access/);
  });
  it('F7 requires piece_id for a multi-piece order',async()=>{
    const order=fixtures.get('MULTI')!;
    const body=await failure(await track(order.waybill),409,'ambiguous_piece_specify_order_item_id');expect(body.required_parameter).toBe('piece_id');
    const chosen=await track(order.waybill,order.pieces[0]);expect(chosen.status).toBe(200);expect((await chosen.json()).tier).toBe('FUZZED');
  });
  it('F8 returns no location or fabricated timestamp without an observation',async()=>{
    const res=await track(fixtures.get('NO_OBS')!.waybill);expect(res.status).toBe(200);
    const body=await res.json();expect(body.current_location).toBeNull();expect(JSON.stringify(body)).not.toContain('observed_at');
  });
  it('F9 keeps exact receiver tracking separate from merchant tracking',async()=>{
    await h.admin.query("UPDATE custody.orders SET status='OUT_FOR_DELIVERY',delivery_lat=31.3261,delivery_lng=75.5761 WHERE id=$1",[standard.id]);
    await h.admin.query("UPDATE custody.order_items SET status='OUT_FOR_DELIVERY' WHERE id=$1",[standard.piece]);
    await h.admin.query("INSERT INTO custody.dispatch_assignments(order_item_id,assigned_user_id,status,rider_last_lat,rider_last_lng,rider_last_ping_at) VALUES($1,$2,'ACTIVE',31.3260,75.5762,now())",[standard.piece,rider]);
    const {rows:[receiver]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code,phone_e164,phone_verified) VALUES('RAWAANA_CUSTOMER','IN','+919876543210',true) RETURNING id");
    const {rows:[session]}=await h.admin.query("SELECT identity.issue_session($1,'RAWAANA_CUSTOMER','ci',60) AS token",[receiver.id]);
    await h.admin.query("INSERT INTO identity.verification_grants(order_id,granted_to_user_id,issuance_version,expires_at) VALUES($1,$2,1,now()+interval '15 minutes')",[standard.id,receiver.id]);
    const {rows:[exact]}=await h.admin.query('SELECT telemetry.get_tracking_response($1,$2,$3) AS result',[standard.id,standard.piece,session.token]);
    expect(exact.result).toMatchObject({tier:'EXACT_LAST_MILE',current_location:{lat:31.326,lng:75.5762,fuzzed_radius_meters:0}});
    const merchant=await track(standard.waybill);expect(merchant.status).toBe(200);
    const coarse=await merchant.json();expect(coarse.tier).toBe('FUZZED');expect(coarse.current_location.fuzzed_radius_meters).toBeGreaterThan(0);
  });
  it('F10 disables caching for location responses',async()=>{const res=await track(standard.waybill);expect(res.headers.get('Cache-Control')).toBe('no-store');});
});
