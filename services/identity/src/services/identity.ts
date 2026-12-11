import type { Pool } from '../db.js';
import { z } from 'zod';
import { challengeResponse, introspection, merchantRequest, merchantResponse, verified } from '../schemas.js';

export class Identity {
  constructor(private pool: Pool) {}
  async issue(app:string, phone:string, reveal:boolean) {
    const permit=await this.pool.query('SELECT identity.consume_login_request($1) AS allowed',[phone]);
    if (permit.rows[0]?.allowed !== true) throw new Error('rate_limited');
    const {rows:[r]}=await this.pool.query('SELECT * FROM identity.issue_login_otp($1,$2)',[app,phone]);
    return challengeResponse.parse({otp_id:r.otp_id, expires_in_seconds:r.expires_in_seconds,delivery:'outbox',
      ...(reveal && r.otp_plaintext ? {otp_plaintext:r.otp_plaintext} : {})});
  }
  async verify(app:string,phone:string,otp:string,device:string) {
    // A standalone pg query commits before its result is mapped to an HTTP error.
    const {rows:[r]}=await this.pool.query('SELECT * FROM identity.verify_login_otp($1,$2,$3,$4)',[app,phone,otp,device]);
    if (r.status!=='OK') throw new Error(r.status);
    return verified.parse({user_id:r.user_id,session_token:r.session_token,app_client_id:app,expires_at:r.session_expires_at.toISOString()});
  }
  async session(token:string) {
    const {rows:[r]}=await this.pool.query('SELECT * FROM identity.verify_session_scoped($1)',[token]);
    if (!r) throw new Error('invalid_session');
    return introspection.parse({...r,expires_at:r.expires_at.toISOString()});
  }
  async revoke(token:string) {
    await this.session(token);
    await this.pool.query('SELECT identity.revoke_session($1)',[token]);
  }
  async merchant(r:z.infer<typeof merchantRequest>) {
    const {rows:[result]}=await this.pool.query('SELECT * FROM identity.authenticate_merchant_api($1,$2,$3,$4,$5,$6,$7)',
      [r.key_id,r.method,r.canonical_path,r.timestamp,r.nonce,r.body_sha256,r.signature]);
    return merchantResponse.parse(result);
  }
  async merchantProfile(token:string) {
    const {rows:[profile]}=await this.pool.query('SELECT * FROM identity.get_merchant_profile($1)',[token]);
    if (!profile) throw new Error('invalid_session');
    return profile;
  }
}
