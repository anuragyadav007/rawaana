import { z } from 'zod';

const positive = z.number().int().positive();
export const policySchema = z.object({
  clients: z.array(z.string().min(1)).nonempty(),
  length: z.literal(6), otp_ttl: positive, max_attempts: positive, cooldown: positive,
  rate_limit: positive, window_seconds: positive, test_mode: z.boolean(),
  interactive_ttl: positive, merchant_ttl: positive, hmac_skew: positive
}).strict();
export type Policy = z.infer<typeof policySchema>;
export const uuid = z.string().uuid();
const phone = z.string().regex(/^\+[1-9]\d{6,14}$/);
export function loginSchemas(policy: Policy) {
  const request = z.object({app_client_id: z.enum(policy.clients), phone_e164: phone}).strict();
  return {request, verify: request.extend({otp: z.string().regex(/^\d{6}$/), device_id: z.string().trim().min(1).max(50)})};
}
export const merchantRequest = z.object({
  key_id: z.string().min(1), method: z.string().min(1), canonical_path: z.string().startsWith('/'),
  timestamp: z.string().datetime({offset:true}), nonce: z.string().min(1),
  body_sha256: z.string().regex(/^[a-f0-9]{64}$/i), signature: z.string().min(1)
}).strict();
export const challengeResponse = z.object({
  otp_id: uuid, expires_in_seconds: positive, delivery: z.literal('outbox'), otp_plaintext: z.string().regex(/^\d{6}$/).optional()
}).strict();
export const sessionResponse = z.object({
  user_id: uuid, app_client_id: z.string().min(1), expires_at: z.string().datetime()
}).strict();
export const introspection = sessionResponse.extend({auth_method: z.enum(['INTERACTIVE','MERCHANT_API'])});
export const verified = sessionResponse.extend({session_token: uuid});
export const merchantResponse = z.object({session_token: uuid, merchant_user_id: uuid}).strict();
