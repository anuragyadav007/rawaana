import {describe,expect,it} from 'vitest';
import {z} from 'zod';
import {problem} from '../../src/errors.js';
import {loginSchemas,challengeResponse,policySchema} from '../../src/schemas.js';
import {Identity} from '../../src/services/identity.js';
import type {Pool} from '../../src/db.js';

const policy=policySchema.parse({clients:['CUSTOMER'],length:6,otp_ttl:300,max_attempts:5,cooldown:30,
  rate_limit:10,window_seconds:300,test_mode:false,interactive_ttl:60,merchant_ttl:15,hmac_skew:300});
describe('identity boundaries',()=>{
  it('checks provisioned audiences, E.164 and the six-digit wire format',()=>{
    const valid={app_client_id:'CUSTOMER',phone_e164:'+919123457890',otp:'001234',device_id:'test'};
    const {verify}=loginSchemas(policy);
    expect(verify.safeParse(valid).success).toBe(true);
    for (const change of [{otp:'12345'},{app_client_id:'unknown'},{phone_e164:'9123457890'},{user_id:'spoof'}]) {
      expect(verify.safeParse({...valid,...change}).success).toBe(false);
    }
  });
  it('maps outcomes without reflecting validator input or a database message',()=>{
    expect(problem(new Error('OTP_LOCKED')).status).toBe(401);
    expect(problem(new Error('required_config_missing: otp.test_mode')).status).toBe(503);
    expect(problem(z.string().safeParse(42).error).status).toBe(400);
    expect(JSON.stringify(problem(new Error('secret SQL payload')))).not.toContain('secret');
  });
  it('omits the OTP even if the database returned it during a policy change',async()=>{
    const pool={query:async(sql:string)=>({rows:sql.includes('consume_login_request')?[{allowed:true}]:
      [{otp_id:'ccef4e78-c1ef-4528-a371-ad6747699780',expires_in_seconds:300,otp_plaintext:'123456'}]})} as Pool;
    const output=await new Identity(pool).issue('CUSTOMER','+919123457890',false);
    expect(challengeResponse.parse(output)).not.toHaveProperty('otp_plaintext');
  });
});
