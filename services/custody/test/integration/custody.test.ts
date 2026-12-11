import {afterAll,beforeAll,describe,expect,it} from 'vitest';
import {createHash,createHmac,randomUUID} from 'node:crypto';
import {Harness} from '../../../identity/test/integration/harness.js';

const h=new Harness();
const quoteSpec={origin_country:'IN',destination_country:'IN',origin_postal:'144001',destination_postal:'110006',service_mode:'EXPRESS',currency_code:'INR',chargeable_weight_minor:2500};
let hubToken='',riderToken='',otherRiderToken='',hubId='',riderId='',otherRiderId='';
let orderId='',waybill='',pieceId='',serial='',assignmentId='',pendingPiece='',unassignedPiece='',unassignedSerial='';
const bindId=randomUUID(),intakeId=randomUUID();
const intakeBody=()=>({barcode_serial:serial,hub_id:hubId,device_event_id:intakeId,lat:31.326,lng:75.5762});
function app(path:string,token:string,method='GET',body?:unknown){return fetch(h.gatewayBase+path,{method,headers:{Authorization:'Bearer '+token,...(body?{'Content-Type':'application/json'}:{}),'X-Device-Id':'ci-device'},body:body?JSON.stringify(body):undefined});}
function signed(path:string,method='GET',body?:unknown,idempotency?:string){
  const raw=body===undefined?'':JSON.stringify(body),timestamp=new Date().toISOString(),nonce=randomUUID();
  const signature=createHmac('sha256',h.secret).update([method,path,timestamp,nonce,createHash('sha256').update(raw).digest('hex')].join('\n')).digest('hex');
  return fetch(h.gatewayBase+path,{method,headers:{'X-Rawaana-Key-Id':'rk_test_ci','X-Rawaana-Timestamp':timestamp,'X-Rawaana-Nonce':nonce,'X-Rawaana-Signature':signature,...(body?{'Content-Type':'application/json'}:{}),...(idempotency?{'Idempotency-Key':idempotency}:{})},body:method==='GET'?undefined:raw});
}
async function denied(response:Response,status:number,code:string){expect(response.status).toBe(status);expect((await response.json()).error_code).toBe(code);}
async function book(mode:'WALLET'|'EXTERNAL_GATEWAY'='WALLET'){
  const q=await signed('/v1/merchant/quotes','POST',quoteSpec,randomUUID());expect(q.status).toBe(200);const quote=await q.json();
  const r=await signed('/v1/merchant/shipments','POST',{quote_id:quote.quote_id,receiver:{name:'Receiver',phone_e164:'+919876543210'},pieces:[{weight_kg:2.5,print_label:true}],payment_mode:mode},randomUUID());
  expect(r.status).toBe(200);return r.json();
}
describe.sequential('G-series custody corridor through Gateway',()=>{
  beforeAll(async()=>{
    await h.start();
    await h.admin.query("UPDATE identity.users SET phone_e164='+919000009951',phone_verified=true,email='custody@ci.rawaana.in',email_verified=true,kyc_level='VERIFIED' WHERE id=$1",[h.merchantUserId]);
    for(const [label,audience] of [['hub','RAWAANA_HUB'],['rider','RAWAANA_RIDER'],['other','RAWAANA_RIDER']] as const){
      const {rows:[user]}=await h.admin.query("INSERT INTO identity.users(app_client_id,country_code,status) VALUES($1,'IN','ACTIVE') RETURNING id",[audience]);
      const {rows:[session]}=await h.admin.query("SELECT identity.issue_session($1,$2,'ci',60) AS token",[user.id,audience]);
      if(label==='hub')hubToken=session.token; else if(label==='rider'){riderToken=session.token;riderId=user.id;}else{otherRiderToken=session.token;otherRiderId=user.id;}
    }
    const {rows:[hub]}=await h.admin.query("INSERT INTO custody.hubs(code,name,country_code,location) VALUES('JAL','Jalandhar','IN',ST_SetSRID(ST_MakePoint(75.5762,31.326),4326)::geography) RETURNING id");hubId=hub.id;
    await h.admin.query("INSERT INTO custody.hubs(code,name,country_code,location) VALUES('DEL','Delhi','IN',ST_SetSRID(ST_MakePoint(77.19,28.65),4326)::geography)");
    await h.admin.query("INSERT INTO finance.ledger_accounts(id,name,type,currency_code) VALUES('00000000-0000-0000-0000-00000000e951','Custody wallet','LIABILITY','INR')");
    await h.admin.query("INSERT INTO finance.merchant_wallets(merchant_id,ledger_account_id,currency_code,balance_minor) VALUES($1,'00000000-0000-0000-0000-00000000e951','INR',500000)",[h.merchantUserId]);
    await h.admin.query("INSERT INTO finance.ledger_journals(transaction_id,request_fingerprint,reference_type) VALUES('00000000-0000-0000-0000-00000000f951','custody-topup','TOPUP')");
    await h.admin.query("INSERT INTO finance.ledger_entries(transaction_id,account_id,amount_minor) VALUES('00000000-0000-0000-0000-00000000f951','00000000-0000-0000-0000-00000000e002',500000),('00000000-0000-0000-0000-00000000f951','00000000-0000-0000-0000-00000000e951',-500000)");
    await h.admin.query("INSERT INTO order_billing.rate_cards(origin_country,destination_country,service_mode,min_weight_minor,max_weight_minor,amount_minor,currency_code,rule_version) VALUES('IN','IN','EXPRESS',0,5000,60000,'INR',1)");
    h.startOrder();h.startCustody();h.startGateway();
    const booked=await book();orderId=booked.order_id;waybill=booked.waybill;pieceId=booked.pieces[0].piece_id;serial=booked.pieces[0].barcode_serial;
    const pending=await book('EXTERNAL_GATEWAY');pendingPiece=pending.pieces[0].piece_id;
    const unassigned=await book();unassignedPiece=unassigned.pieces[0].piece_id;unassignedSerial=unassigned.pieces[0].barcode_serial;
  },360000);
  afterAll(()=>h.stop(),90000);
  it('G1 creates one active manual assignment and ASSIGNED event',async()=>{
    const r=await app('/v1/app/hub/assignments',hubToken,'POST',{order_item_id:pieceId,rider_user_id:riderId,reason:'Pickup from merchant'});expect(r.status).toBe(201);assignmentId=(await r.json()).assignment_id;
    expect((await h.admin.query("SELECT status FROM custody.dispatch_assignments WHERE id=$1",[assignmentId])).rows[0].status).toBe('ACTIVE');
    expect((await h.admin.query("SELECT count(*)::int AS n FROM custody.custody_events WHERE order_item_id=$1 AND event_type='ASSIGNED'",[pieceId])).rows[0].n).toBe(1);
  });
  it('G2 rejects a second active assignment',async()=>denied(await app('/v1/app/hub/assignments',hubToken,'POST',{order_item_id:pieceId,rider_user_id:otherRiderId,reason:'Duplicate pickup task'}),409,'assignment_already_active'));
  it('G3 rejects a rider creating a hub assignment',async()=>denied(await app('/v1/app/hub/assignments',riderToken,'POST',{order_item_id:pieceId,rider_user_id:riderId,reason:'Unauthorized pickup'}),403,'wrong_audience'));
  it('G4 rejects pending-payment dispatch',async()=>denied(await app('/v1/app/hub/assignments',hubToken,'POST',{order_item_id:pendingPiece,rider_user_id:riderId,reason:'Pending payment task'}),409,'order_not_booked'));
  it('G5 binds the assigned piece, replays, and conflicts reused scan IDs',async()=>{
    const body={barcode_serial:serial,order_item_id:pieceId,scan_request_id:bindId,lat:31.326,lng:75.5762};
    const first=await app('/v1/app/rider/scans/bind',riderToken,'POST',body);expect(first.status).toBe(201);expect(await first.json()).toMatchObject({status:'BOUND',replay:false});
    const again=await app('/v1/app/rider/scans/bind',riderToken,'POST',body);expect(again.status).toBe(200);expect(await again.json()).toMatchObject({barcode_serial:serial,order_item_id:pieceId,replay:true});
    await denied(await app('/v1/app/rider/scans/bind',riderToken,'POST',{...body,barcode_serial:unassignedSerial}),409,'scan_request_conflict');
  });
  it('G6 rejects a bind without active assignment',async()=>denied(await app('/v1/app/rider/scans/bind',riderToken,'POST',{barcode_serial:unassignedSerial,order_item_id:unassignedPiece,scan_request_id:randomUUID(),lat:31.326,lng:75.5762}),403,'actor_not_assigned'));
  it('G10 ingests rider GPS and exposes a fresh merchant observation',async()=>{
    const ping=await app('/v1/app/rider/gps',riderToken,'POST',{assignment_id:assignmentId,lat:31.326,lng:75.5762});expect(ping.status).toBe(204);
    const tracking=await signed('/v1/merchant/shipments/'+waybill+'/tracking');expect(tracking.status).toBe(200);const body=await tracking.json();expect(body.tier).toBe('FUZZED');expect(new Date(body.current_location.observed_at).getTime()).toBeGreaterThan(Date.now()-60000);
  });
  it('G11 rejects another rider writing GPS',async()=>denied(await app('/v1/app/rider/gps',otherRiderToken,'POST',{assignment_id:assignmentId,lat:31.326,lng:75.5762}),403,'gps_writer_not_assigned_or_inactive'));
  it('G12 enforces both app audiences',async()=>{
    await denied(await app('/v1/app/rider/assignments',hubToken),403,'wrong_audience');
    await denied(await app('/v1/app/hub/scans/intake',riderToken,'POST',intakeBody()),403,'wrong_audience');
  });
  it('G7 intakes a bound parcel, projects hub and completes assignment',async()=>{
    const r=await app('/v1/app/hub/scans/intake',hubToken,'POST',intakeBody());expect(r.status).toBe(201);expect(await r.json()).toMatchObject({replay:false,status:'HUB_INTAKE',hub_id:hubId});
    const {rows:[order]}=await h.admin.query('SELECT current_hub_id,status FROM custody.orders WHERE id=$1',[orderId]);expect(order).toMatchObject({current_hub_id:hubId,status:'AT_ORIGIN_HUB'});
    expect((await h.admin.query('SELECT status FROM custody.dispatch_assignments WHERE id=$1',[assignmentId])).rows[0].status).toBe('COMPLETED');
  });
  it('G8 replays intake without duplicate custody event',async()=>{
    const r=await app('/v1/app/hub/scans/intake',hubToken,'POST',intakeBody());expect(r.status).toBe(200);expect((await r.json()).replay).toBe(true);
    expect((await h.admin.query('SELECT count(*)::int AS n FROM custody.custody_events WHERE device_event_id=$1',[intakeId])).rows[0].n).toBe(1);
  });
  it('G9 rejects an unbound barcode at intake',async()=>denied(await app('/v1/app/hub/scans/intake',hubToken,'POST',{barcode_serial:unassignedSerial,hub_id:hubId,device_event_id:randomUUID(),lat:31.326,lng:75.5762}),409,'barcode_not_bound'));
  it('G13 golden path ends with hub observation and an empty rider worklist',async()=>{
    const work=await app('/v1/app/rider/assignments',riderToken);expect(work.status).toBe(200);expect(await work.json()).toEqual([]);
    const {rows:[event]}=await h.admin.query("SELECT occurred_at FROM custody.custody_events WHERE device_event_id=$1 AND event_type='HUB_INTAKE'",[intakeId]);
    const tracking=await signed('/v1/merchant/shipments/'+waybill+'/tracking');expect(tracking.status).toBe(200);const body=await tracking.json();expect(new Date(body.current_location.observed_at).getTime()).toBe(event.occurred_at.getTime());
  });
});
