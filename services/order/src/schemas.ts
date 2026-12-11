import {z} from 'zod';

const country=z.string().regex(/^[A-Z]{2}$/);
const currency=z.string().regex(/^[A-Z]{3}$/);
const postal=z.string().min(1).max(20);
export const quoteRequest=z.object({
  origin_country:country,destination_country:country,
  origin_postal:postal.optional(),destination_postal:postal.optional(),
  service_mode:z.string().min(1).max(20),currency_code:currency,
  chargeable_weight_minor:z.number().int().positive()
}).strict();
const dimensions=z.object({l:z.number().positive(),w:z.number().positive(),h:z.number().positive()}).strict();
export const bookingRequest=z.object({
  quote_id:z.string().uuid(),
  receiver:z.object({name:z.string().min(1),phone_e164:z.string().regex(/^\+[1-9]\d{6,14}$/),address_text:z.string().min(1).optional()}).strict(),
  pieces:z.array(z.object({weight_kg:z.number().positive(),dims_cm:dimensions.optional(),print_label:z.boolean()}).strict()).min(1),
  payment_mode:z.enum(['WALLET','EXTERNAL_GATEWAY']),
  sensitivity_tier:z.enum(['STANDARD','HIGH_VALUE','SENSITIVE']).optional()
}).strict();
export const bearer=z.string().uuid();
