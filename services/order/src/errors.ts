import type {ErrorRequestHandler,Response} from 'express';
import {ZodError} from 'zod';

const statuses:Record<string,number>={
  invalid_session:401,wrong_auth_method:403,not_a_verified_merchant:403,quote_not_owned:403,order_not_owned:403,
  quote_not_found:404,order_not_found:404,idempotency_conflict:409,idempotency_in_progress:409,
  insufficient_funds:402,quote_expired:422,quote_mismatch:422,no_rate_found:422,quote_spec_incomplete:422,
  receiver_phone_required:400,pieces_required:400,unsupported_payment_mode:400,idempotency_key_required:400,
  invalid_request:400,config_unavailable:503,database_unavailable:503,
  unauthorized_tracking_access:403,ambiguous_piece_specify_order_item_id:409,piece_not_found:404
};
export function problem(res:Response,code:string){
  const status=statuses[code]??500;
  res.status(status).type('application/problem+json').json({type:'about:blank',title:code.replaceAll('_',' '),status,error_code:code,request_id:res.locals.requestId,
    ...(code==='ambiguous_piece_specify_order_item_id'?{required_parameter:'piece_id'}:{})});
}
export const errorHandler:ErrorRequestHandler=(err,_req,res,_next)=>{
  const message=err instanceof Error?err.message:'';
  const code=err instanceof ZodError || (err as {type?:string})?.type==='entity.parse.failed'?'invalid_request':message.startsWith('required_config_missing:')?'config_unavailable':Object.hasOwn(statuses,message)?message:'internal_error';
  problem(res,code);
};
