import {GenericContainer,Network,Wait,type StartedNetwork,type StartedTestContainer} from 'testcontainers';
import {execFileSync} from 'node:child_process';
import {randomBytes,randomUUID} from 'node:crypto';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import pg from 'pg';

export class Harness {
  network?:StartedNetwork;
  db?:StartedTestContainer;
  admin!:pg.Pool;
  base='';
  gatewayBase='';
  orderBase='';
  custodyBase='';
  merchantUserId='';
  readonly credential=randomBytes(32).toString('hex');
  readonly secret=randomBytes(32).toString('hex');
  private env:NodeJS.ProcessEnv={};
  private readonly project='identity-'+randomUUID().slice(0,8);
  private readonly identityCompose=fileURLToPath(new URL('../../compose.yaml',import.meta.url));
  private readonly gatewayCompose=fileURLToPath(new URL('../../../gateway/compose.yaml',import.meta.url));
  private readonly orderCompose=fileURLToPath(new URL('../../../order/compose.yaml',import.meta.url));
  private readonly custodyCompose=fileURLToPath(new URL('../../../custody/compose.yaml',import.meta.url));
  private readonly sqlDir=fileURLToPath(new URL('../../../../docs/wave1-step1-verification/',import.meta.url));
  compose(...args:string[]) {
    return execFileSync('docker',['compose','-f',this.identityCompose,'-p',this.project,...args],{env:this.env,encoding:'utf8',timeout:240000,stdio:['ignore','pipe','pipe']});
  }
  composeGateway(...args:string[]) {
    return execFileSync('docker',['compose','-f',this.gatewayCompose,'-p',this.project+'-edge',...args],{env:this.env,encoding:'utf8',timeout:240000,stdio:['ignore','pipe','pipe']});
  }
  composeOrder(...args:string[]) {
    return execFileSync('docker',['compose','-f',this.orderCompose,'-p',this.project+'-order',...args],{env:this.env,encoding:'utf8',timeout:240000,stdio:['ignore','pipe','pipe']});
  }
  composeCustody(...args:string[]) {
    return execFileSync('docker',['compose','-f',this.custodyCompose,'-p',this.project+'-custody',...args],{env:this.env,encoding:'utf8',timeout:240000,stdio:['ignore','pipe','pipe']});
  }
  async start() {
    this.network=await new Network().start();
    const sql=this.sqlDir;
    const password=randomBytes(24).toString('hex');
    this.db=await new GenericContainer('postgis/postgis:16-3.4')
      .withEnvironment({POSTGRES_PASSWORD:password,POSTGRES_DB:'identity_test'})
      .withNetwork(this.network).withNetworkAliases('pg').withExposedPorts(5432)
      .withCopyDirectoriesToContainer([{source:sql,target:'/sql'}])
      .withWaitStrategy(Wait.forLogMessage('database system is ready to accept connections',2)).start();
    this.admin=new pg.Pool({host:this.db.getHost(),port:this.db.getMappedPort(5432),database:'identity_test',user:'postgres',password});
    const apply=async(file:string,env:Record<string,string>={})=>{
      const result=await this.db!.exec(['psql','-X','-U','postgres','-d','identity_test','-v','ON_ERROR_STOP=1','-f','/sql/'+file],{env});
      if(result.exitCode!==0) throw new Error('Migration '+file+' failed: '+result.output.split('\n').filter(s=>s.includes('ERROR:')).join('\n'));
    };
    for(const file of ['wave1_step1_canonical','wave1_step1_amendment_v3_4','wave1_step1_amendment_v3_6','wave1_step2_migration',
      'wave1_step2_amendment_v2','wave1_step2_5_config','wave1_step2_5_rewire','wave1_step3_identity_schema','wave1_step3_gateway_schema','wave1_step3_order_schema','wave1_step3_tracking_schema','wave1_step3_custody_schema']) await apply(file+'.sql');
    // Two real session principals exercise the production configuration approval path.
    const {rows:[position]}=await this.admin.query("INSERT INTO identity.positions(title,department,scope_geo) VALUES('Trust','TRUST','{\"type\":\"GLOBAL\"}') RETURNING id");
    const sessions:string[]=[];
    for (const _ of [1,2]) {
      const {rows:[actor]}=await this.admin.query("INSERT INTO identity.users(app_client_id,country_code) VALUES('RAWAANA_ADMIN','IN') RETURNING id");
      await this.admin.query('INSERT INTO identity.user_positions(user_id,position_id) VALUES($1,$2)',[actor.id,position.id]);
      const {rows:[s]}=await this.admin.query("SELECT identity.issue_session($1,'RAWAANA_ADMIN','ci',60) AS token",[actor.id]);
      sessions.push(s.token);
    }
    await apply('wave1_step3_identity_defaults.sql',{IDENTITY_CONFIG_MAKER:sessions[0],IDENTITY_CONFIG_CHECKER:sessions[1]});
    for(const [key,value] of [['gateway.rate_limit.auth_otp_per_minute',20],['gateway.rate_limit.merchant_per_minute',120],['gateway.rate_limit.default_per_minute',300]] as const) {
      const {rows:[proposal]}=await this.admin.query("SELECT platform.propose_config($1,'GLOBAL',to_jsonb($2::integer),now(),'Provision initial gateway rate limit',$3) AS version",[key,value,sessions[0]]);
      await this.admin.query("SELECT platform.review_config($1,'GLOBAL',$2,true,'Approve initial gateway rate limit',$3)",[key,proposal.version,sessions[1]]);
    }
    const businessSessions:string[]=[];
    for(const department of ['GROWTH','FINANCE']) {
      const {rows:[position]}=await this.admin.query("INSERT INTO identity.positions(title,department,scope_geo) VALUES($1,$1,'{\"type\":\"GLOBAL\"}') RETURNING id",[department]);
      const {rows:[actor]}=await this.admin.query("INSERT INTO identity.users(app_client_id,country_code) VALUES('RAWAANA_ADMIN','IN') RETURNING id");
      await this.admin.query('INSERT INTO identity.user_positions(user_id,position_id) VALUES($1,$2)',[actor.id,position.id]);
      const {rows:[session]}=await this.admin.query("SELECT identity.issue_session($1,'RAWAANA_ADMIN','ci',60) AS token",[actor.id]);
      businessSessions.push(session.token);
    }
    const {rows:[ttl]}=await this.admin.query("SELECT platform.propose_config('quote.ttl_minutes','GLOBAL',to_jsonb(60),now(),'Provision initial merchant quote lifetime',$1) AS version",[businessSessions[0]]);
    await this.admin.query("SELECT platform.review_config('quote.ttl_minutes','GLOBAL',$1,true,'Approve initial merchant quote lifetime',$2)",[ttl.version,businessSessions[1]]);
    const opsSessions:string[]=[];
    const {rows:[opsPosition]}=await this.admin.query("INSERT INTO identity.positions(title,department,scope_geo) VALUES('Hub operations','OPS','{\"type\":\"GLOBAL\"}') RETURNING id");
    for(const _ of [1,2]) {
      const {rows:[actor]}=await this.admin.query("INSERT INTO identity.users(app_client_id,country_code) VALUES('RAWAANA_ADMIN','IN') RETURNING id");
      await this.admin.query('INSERT INTO identity.user_positions(user_id,position_id) VALUES($1,$2)',[actor.id,opsPosition.id]);
      const {rows:[session]}=await this.admin.query("SELECT identity.issue_session($1,'RAWAANA_ADMIN','ci',60) AS token",[actor.id]);
      opsSessions.push(session.token);
    }
    const {rows:[reason]}=await this.admin.query("SELECT platform.propose_config('custody.assignment_reason_min_chars','GLOBAL',to_jsonb(10),now(),'Provision manual assignment reason length',$1) AS version",[opsSessions[0]]);
    await this.admin.query("SELECT platform.review_config('custody.assignment_reason_min_chars','GLOBAL',$1,true,'Approve manual assignment reason length',$2)",[reason.version,opsSessions[1]]);
    const kek=randomBytes(32).toString('hex');
    await this.admin.query("INSERT INTO identity.kms_secrets VALUES ('merchant_api_kek',$1,now())",[kek]);
    const {rows:[merchant]}=await this.admin.query("INSERT INTO identity.users(app_client_id,country_code,account_type) VALUES('RAWAANA_CUSTOMER','IN','BUSINESS') RETURNING id");
    this.merchantUserId=merchant.id;
    await this.admin.query("INSERT INTO identity.merchant_api_keys(key_id,merchant_user_id,key_secret_encrypted,key_secret_digest,status) VALUES ('rk_test_ci',$1,public.pgp_sym_encrypt($2,$3),public.digest($2::text,'sha256'),'ACTIVE')",[merchant.id,this.secret,kek]);
    const runtimePassword=randomBytes(24).toString('hex');
    await this.admin.query("ALTER ROLE svc_identity PASSWORD '"+runtimePassword+"'");
    const gatewayPassword=randomBytes(24).toString('hex');
    await this.admin.query("ALTER ROLE svc_gateway PASSWORD '"+gatewayPassword+"'");
    const orderPassword=randomBytes(24).toString('hex');
    await this.admin.query("ALTER ROLE svc_order PASSWORD '"+orderPassword+"'");
    const custodyPassword=randomBytes(24).toString('hex');
    await this.admin.query("ALTER ROLE svc_custody PASSWORD '"+custodyPassword+"'");
    this.env={...process.env,IDENTITY_DATABASE_URL:'postgres://svc_identity:'+runtimePassword+'@pg/identity_test',
      GATEWAY_DATABASE_URL:'postgres://svc_gateway:'+gatewayPassword+'@pg/identity_test',GATEWAY_PORT:'0',
      ORDER_DATABASE_URL:'postgres://svc_order:'+orderPassword+'@pg/identity_test',ORDER_PORT:'0',
      CUSTODY_DATABASE_URL:'postgres://svc_custody:'+custodyPassword+'@pg/identity_test',CUSTODY_PORT:'0',
      IDENTITY_GATEWAY_TOKEN:this.credential,IDENTITY_PORT:'0',IDENTITY_NETWORK:this.network.getName(),IDENTITY_NODE_ENV:'production'};
    this.compose('up','--build','-d','--wait');
    this.base='http://'+this.compose('port','identity','3000').trim();
  }
  startGateway() {
    this.composeGateway('up','--build','-d','--wait');
    this.gatewayBase='http://'+this.composeGateway('port','gateway','3100').trim();
  }
  startOrder() {
    this.composeOrder('up','--build','-d','--wait');
    this.orderBase='http://'+this.composeOrder('port','order','3000').trim();
  }
  startCustody() {
    this.composeCustody('up','--build','-d','--wait');
    this.custodyBase='http://'+this.composeCustody('port','custody','3000').trim();
  }
  restartGateway() {
    this.composeGateway('up','-d','--force-recreate','--wait');
    this.gatewayBase='http://'+this.composeGateway('port','gateway','3100').trim();
  }
  restart(mode:'production'|'test') {
    this.env.IDENTITY_NODE_ENV=mode;
    this.compose('up','-d','--force-recreate','--wait');
    this.base='http://'+this.compose('port','identity','3000').trim();
  }
  async stop() {
    try { if(this.gatewayBase)this.composeGateway('down'); if(this.orderBase)this.composeOrder('down'); if(this.custodyBase)this.composeCustody('down'); if(this.env.IDENTITY_NETWORK) this.compose('down'); }
    finally { await this.admin?.end(); await this.db?.stop(); await this.network?.stop(); }
  }
}
