import {describe,expect,it} from 'vitest';
import {bookingRequest,quoteRequest} from '../../src/schemas.js';

describe('Order HTTP boundary',()=>{
  it('requires a positive quote weight and rejects extra priced fields',()=>{
    const quote={origin_country:'IN',destination_country:'IN',service_mode:'EXPRESS',currency_code:'INR',chargeable_weight_minor:2500};
    expect(quoteRequest.safeParse(quote).success).toBe(true);
    expect(quoteRequest.safeParse({...quote,chargeable_weight_minor:0}).success).toBe(false);
    expect(quoteRequest.safeParse({...quote,amount_minor:1}).success).toBe(false);
  });
  it('requires E.164 receiver and at least one physical piece',()=>{
    const base={quote_id:'00000000-0000-4000-8000-000000000001',receiver:{name:'Recipient',phone_e164:'+919876543210'},pieces:[{weight_kg:2.5,print_label:true}],payment_mode:'WALLET'};
    expect(bookingRequest.safeParse(base).success).toBe(true);
    expect(bookingRequest.safeParse({...base,pieces:[]}).success).toBe(false);
    expect(bookingRequest.safeParse({...base,receiver:{...base.receiver,phone_e164:'9876543210'}}).success).toBe(false);
  });
});
