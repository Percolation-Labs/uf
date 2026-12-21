// Optional Node desktop adapter example; the UF core tests do not invoke Node.
import assert from 'node:assert/strict';
import {execFileSync, spawn} from 'node:child_process';
import {mkdtempSync, readFileSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {setTimeout as sleep} from 'node:timers/promises';
const uf = process.env.UF_BIN ?? fileURLToPath(new URL('../../uf', import.meta.url));
const tmp = mkdtempSync(`${tmpdir()}/uf-desktop-`);
const original = process.cwd();
const cli = (...args) => execFileSync(uf,args,{encoding:'utf8'}).trim();
const frame = (method,id,params={}) => JSON.stringify({jsonrpc:'2.0',method,id,params})+'\n';
const init = frame('initialize',1,{protocolVersion:'2025-06-18',capabilities:{},clientInfo:{name:'test',version:'1'}});
const frames = init+frame('notifications/initialized')+frame('tools/list',2)+frame('tools/call','run',{name:'split',arguments:{total:100,people:3}});
const port = process.env.UF_EXAMPLE_PORT ?? '18986';
let server;
try {
  process.chdir(tmp); cli('init','Desk Example'); process.chdir('Desk Example');
  cli('build'); const token = cli('token','sam','--scopes','quote:read');
  const bundle = '.uf/desktop.mcpb';
  const entries = execFileSync('unzip',['-Z1',bundle],{encoding:'utf8'}).trim().split('\n').sort();
  assert.deepEqual(entries,['manifest.json','server/index.cjs']);
  const extract = name => execFileSync('unzip',['-p',bundle,name],{encoding:'utf8'});
  const manifest = JSON.parse(extract('manifest.json'));
  assert.equal(manifest.name,'uf-desk-example'); assert(manifest.user_config.token.sensitive);
  assert(manifest.tools_generated && !manifest.tools);
  for (const entry of entries) assert(!extract(entry).includes(token) && !extract(entry).includes(readFileSync('.env','utf8').trim()));
  writeFileSync('desktop.cjs',extract('server/index.cjs'));
  const exchange = (bearer,input) => new Promise((resolve,reject)=>{
    const child=spawn('node',['desktop.cjs'],{env:{...process.env,UF_TOKEN:bearer,UF_PORT:port},timeout:10000});
    let out='',err=''; child.stdout.on('data',s=>out+=s); child.stderr.on('data',s=>err+=s);
    child.on('error',reject); child.on('exit',code=>{
      try { assert.equal(code,0,err); assert(!(out+err).includes(bearer)); resolve(out.trim().split('\n').map(JSON.parse)); }
      catch(error){reject(error);}
    }); child.stdin.end(input);
  });
  server=spawn(uf,['serve','--port',port],{stdio:'ignore'});
  let ready=false;
  for(let i=0;i<100;i++) {
    assert.equal(server.exitCode,null);
    try { if((await fetch(`http://127.0.0.1:${port}/docs`)).ok){ready=true;break;} } catch {}
    await sleep(100);
  }
  assert(ready);
  const messages=await exchange(token,frames);
  assert.deepEqual(messages.map(m=>m.id),[1,2,'run']);
  assert.deepEqual(messages[2].result.structuredContent,{each:33,remainder:1});
  const denied=await exchange(cli('token','sam','--scopes',''),frames);
  assert.deepEqual(denied[1].result.tools,[]); assert(denied[2].error || denied[2].result.isError);
  assert.equal((await exchange('not-a-token',frame('tools/list',3)))[0].error.code,-32001);
  await new Promise(resolve=>{server.once('exit',resolve);server.kill();}); server=null;
  assert((await exchange(token,frame('tools/list',3)))[0].error);
  cli('bundle','--node',resolve('desktop.cjs'),'desk-example');
  assert.equal(extract('server/index.cjs'),readFileSync('desktop.cjs','utf8'));
  assert(!JSON.parse(extract('manifest.json')).user_config);
  console.log('PASS optional desktop packaging and scoped adapter');
} finally {
  if(server) await new Promise(resolve=>{server.once('exit',resolve);server.kill();});
  process.chdir(original); rmSync(tmp,{recursive:true});
}
