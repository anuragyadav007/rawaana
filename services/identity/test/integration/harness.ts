import {GenericContainer,Network,Wait,type StartedNetwork,type StartedTestContainer} from 'testcontainers';
import {execFileSync} from 'node:child_process';
import {randomBytes,randomUUID} from 'node:crypto';
import {resolve} from 'node:path';
import pg from 'pg';

export class Harness {
  network?:StartedNetwork;
  db?:StartedTestContainer;
  admin!:pg.Pool;
  base='';
  readonly credential=randomBytes(32).toString('hex');
  readonly secret=randomBytes(32).toString('hex');
  private env:NodeJS.ProcessEnv={};
  private readonly project='identity-'+randomUUID().slice(0,8);
  compose(...args:string[]) {
    return execFileSync('docker',['compose','-p',this.project,...args],{env:this.env,encoding:'utf8',timeout:240000,stdio:['ignore','pipe','pipe']});
  }
  async start() {
    this.network=await new Network().start();
    const sql=resolve('../../docs/wave1-step1-verification');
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
      'wave1_step2_amendment_v2','wave1_step2_5_config','wave1_step2_5_rewire','wave1_step3_identity_schema']) await apply(file+'.sql');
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
    const kek=randomBytes(32).toString('hex');
    await this.admin.query("INSERT INTO identity.kms_secrets VALUES ('merchant_api_kek',$1,now())",[kek]);
    const {rows:[merchant]}=await this.admin.query("INSERT INTO identity.users(app_client_id,country_code,account_type) VALUES('RAWAANA_CUSTOMER','IN','BUSINESS') RETURNING id");
    await this.admin.query("INSERT INTO identity.merchant_api_keys(key_id,merchant_user_id,key_secret_encrypted,key_secret_digest,status) VALUES ('rk_test_ci',$1,public.pgp_sym_encrypt($2,$3),public.digest($2::text,'sha256'),'ACTIVE')",[merchant.id,this.secret,kek]);
    const runtimePassword=randomBytes(24).toString('hex');
    await this.admin.query("ALTER ROLE svc_identity PASSWORD '"+runtimePassword+"'");
    this.env={...process.env,IDENTITY_DATABASE_URL:'postgres://svc_identity:'+runtimePassword+'@pg/identity_test',
      IDENTITY_GATEWAY_TOKEN:this.credential,IDENTITY_PORT:'0',IDENTITY_NETWORK:this.network.getName(),IDENTITY_NODE_ENV:'production'};
    this.compose('up','--build','-d','--wait');
    this.base='http://'+this.compose('port','identity','3000').trim();
  }
  restart(mode:'production'|'test') {
    this.env.IDENTITY_NODE_ENV=mode;
    this.compose('up','-d','--force-recreate','--wait');
    this.base='http://'+this.compose('port','identity','3000').trim();
  }
  async stop() {
    try { if(this.env.IDENTITY_NETWORK) this.compose('down'); }
    finally { await this.admin?.end(); await this.db?.stop(); await this.network?.stop(); }
  }
}
