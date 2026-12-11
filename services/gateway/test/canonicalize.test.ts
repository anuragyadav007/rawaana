import {describe,it,expect} from 'vitest';
import {canonicalPath,bodyHash} from '../src/canonicalize.js';
import {TokenBucket} from '../src/rateLimit.js';
describe('merchant request contract',()=>{
 it('sorts raw query pairs by ASCII key and repeated values',()=>{
   expect(canonicalPath('/v1/merchant/whoami?b=2&a=1')).toBe('/v1/merchant/whoami?a=1&b=2');
   expect(canonicalPath('/x?z=%2F&a=%20&a=%2F')).toBe('/x?a=%20&a=%2F&z=%2F');
   expect(bodyHash(Buffer.alloc(0))).toBe('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
 });
 it('refills its bucket after a minute',()=>{
   const bucket=new TokenBucket();expect(bucket.consume('a',1,0).allowed).toBe(true);
   expect(bucket.consume('a',1,1).allowed).toBe(false);
   expect(bucket.consume('a',1,60000).allowed).toBe(true);
 });
});
