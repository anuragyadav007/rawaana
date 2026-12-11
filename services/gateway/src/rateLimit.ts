export class TokenBucket {
  private buckets=new Map<string,{tokens:number,time:number}>();
  consume(key:string,limit:number,now=Date.now()) {
    const previous=this.buckets.get(key);
    const tokens=Math.min(limit,(previous?.tokens??limit)+(now-(previous?.time??now))*limit/60000);
    if(tokens<1) {this.buckets.set(key,{tokens,time:now});return {allowed:false,retryAfter:Math.max(1,Math.ceil((1-tokens)*60/limit))};}
    this.buckets.set(key,{tokens:tokens-1,time:now});return {allowed:true,retryAfter:0};
  }
}
