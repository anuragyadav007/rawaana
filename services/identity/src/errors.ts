import type { ErrorRequestHandler } from 'express';
import { z } from 'zod';

const statusByCode: Record<string,number> = {
  invalid_request:400, app_client_not_found:400, invalid_e164:400, invalid_device:400,
  INVALID_OTP:401, OTP_EXPIRED:401, OTP_LOCKED:401, invalid_session:401,
  invalid_api_key:401, invalid_signature:401, stale_timestamp:401, replay_detected:401,
  SIGNUP_NOT_ALLOWED:403, ACCOUNT_NOT_ACTIVE:403, account_not_active:403, gateway_only:403,
  wrong_auth_method:403,
  otp_cooldown:409, rate_limited:429, config_unavailable:503, database_unavailable:503,
  signup_country_unconfigured:503, kms_key_not_configured:503, payload_too_large:413
};
export function problem(err: unknown) {
  const message = err instanceof Error ? err.message : '';
  let code = Object.hasOwn(statusByCode,message) ? message : 'internal_error';
  if (err instanceof z.ZodError || (err as {type?: string})?.type === 'entity.parse.failed') code='invalid_request';
  if ((err as {type?:string})?.type === 'entity.too.large') code='payload_too_large';
  if (message.startsWith('required_config_missing:')) code='config_unavailable';
  return {type:'about:blank', title:code.replaceAll('_',' '), status:statusByCode[code] ?? 500, code};
}
export const errorHandler: ErrorRequestHandler = (err, _req, res, _next) => {
  const body=problem(err);
  res.status(body.status).type('application/problem+json').json({...body,request_id:res.locals.requestId});
};
