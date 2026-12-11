import type {ErrorRequestHandler,Response} from 'express';
import {ZodError} from 'zod';

const statuses:Record<string,number>={
  invalid_session:401,wrong_audience:403,actor_not_assigned:403,gps_writer_not_assigned_or_inactive:403,
  barcode_not_found:404,piece_not_found:404,hub_not_found:404,rider_not_found:404,
  invalid_barcode_format:400,invalid_barcode_luhn:400,reason_required:400,invalid_request:400,invalid_device_event:400,
  scan_request_conflict:409,device_event_conflict:409,assignment_already_active:409,
  barcode_already_bound_conflict:409,piece_already_bound_conflict:409,piece_already_bound_to_different_serial:409,
  order_not_booked:409,order_not_bindable:409,piece_not_booked:409,piece_not_picked_up:409,barcode_not_bound:409,
  barcode_lost:409,barcode_voided:409,barcode_range_lost:409,barcode_reserved_for_other_piece:409,
  barcode_reserved_by_other:409,barcode_belongs_to_assigned_roll:409,invalid_rider:409,
  config_unavailable:503,database_unavailable:503
};
export function problem(res:Response,code:string){
  const status=statuses[code]??500;
  return res.status(status).type('application/problem+json').json({type:'about:blank',title:code.replaceAll('_',' '),status,error_code:code,request_id:res.locals.requestId});
}
export const errorHandler:ErrorRequestHandler=(err,_req,res,_next)=>{
  const message=err instanceof Error?err.message:'';
  const code=err instanceof ZodError || (err as {type?:string})?.type==='entity.parse.failed'?'invalid_request':message.startsWith('required_config_missing:')?'config_unavailable':Object.hasOwn(statuses,message)?message:'internal_error';
  problem(res,code);
};
