import {createHash} from 'node:crypto';
export function canonicalPath(url:string) {
  const split=url.indexOf('?');
  if(split<0) return url;
  const pairs=url.slice(split+1).split('&').map(raw=>{
    const index=raw.indexOf('=');
    return {key:index<0?raw:raw.slice(0,index),value:index<0?'':raw.slice(index+1)};
  });
  const compare=(a:string,b:string)=>Buffer.compare(Buffer.from(a),Buffer.from(b));
  pairs.sort((a,b)=>compare(a.key,b.key)||compare(a.value,b.value));
  return url.slice(0,split)+'?'+pairs.map(({key,value})=>key+'='+value).join('&');
}
export const bodyHash=(raw:Buffer)=>createHash('sha256').update(raw).digest('hex');
