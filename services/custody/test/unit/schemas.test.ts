import {describe,expect,it} from 'vitest';
import {assignmentRequest,bindRequest,gpsRequest,intakeRequest} from '../../src/schemas.js';

const id='00000000-0000-4000-8000-000000000001';
describe('Custody HTTP boundaries',()=>{
  it('requires idempotency IDs and valid coordinates for physical scans',()=>{
    expect(bindRequest.safeParse({barcode_serial:'1000000016',order_item_id:id,scan_request_id:id,lat:31.326,lng:75.576}).success).toBe(true);
    expect(bindRequest.safeParse({barcode_serial:'1000000016',order_item_id:id,lat:31.326,lng:75.576}).success).toBe(false);
    expect(intakeRequest.safeParse({barcode_serial:'1000000016',hub_id:id,device_event_id:id,lat:100,lng:75.576}).success).toBe(false);
  });
  it('rejects unknown fields and invalid assignment or GPS payloads',()=>{
    expect(assignmentRequest.safeParse({order_item_id:id,rider_user_id:id,reason:'pickup',admin:true}).success).toBe(false);
    expect(gpsRequest.safeParse({assignment_id:id,lat:31.326,lng:181}).success).toBe(false);
  });
});
