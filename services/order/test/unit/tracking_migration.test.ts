import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';
import {expect,it} from 'vitest';

it('preserves the signed-off privacy body byte for byte',()=>{
  const root=resolve('../../docs/wave1-step1-verification');
  const source=readFileSync(resolve(root,'wave1_step2_5_rewire.sql'),'utf8');
  const amendment=readFileSync(resolve(root,'wave1_step3_tracking_schema.sql'),'utf8');
  const section=(sql:string)=>{
    const start=sql.indexOf('    -- 3. Privacy tiers',sql.indexOf('CREATE OR REPLACE FUNCTION telemetry.get_tracking_response('));
    const end=sql.indexOf('$$;',start)+3;
    expect(start).toBeGreaterThan(-1);expect(end).toBeGreaterThan(start);
    return sql.slice(start,end);
  };
  expect(section(amendment)).toBe(section(source));
});
