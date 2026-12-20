# /// script
# dependencies = ["httpx", "jsonschema", "grpcio"]
# ///
"""Queue placement, workflow coordination and scale-to-zero-safe metrics."""
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
from execution import UF, PROJECT, cli, compose, local, port, sql, status

SOURCE = '''[@@@policy (Policy.security (Security.require ["jobs:run"]))]
type number = { value : int } [@@topic "numbers"] [@@version 1]
type numbers = { values : int list }
type total = { total : int; values : int list }
let%universal double : number -> (number,string) result = fun q -> Ok {value=q.value*2}
[@@description "CPU step"] [@@exposure Internal] [@@queue "cpu"]
let%universal increment : number -> (number,string) result = fun q -> Ok {value=q.value+1}
[@@description "GPU step"] [@@exposure Internal] [@@queue "gpu"]
let%universal reduce : numbers -> (total,string) result =
 fun q -> Ok {total=List.fold_left (+) 0 q.values;values=q.values}
[@@description "GPU reduction"] [@@exposure Internal] [@@queue "gpu"]
let%workflow chain : number -> number Workflow.t = fun q ->
 let* doubled = double q in increment doubled
[@@description "Cross-queue chain"] [@@queue "control"]
let%workflow mapped : numbers -> total Workflow.t = fun q ->
 let* parts = Workflow.map ~concurrency:2 double (List.map (fun value -> {value}) q.values) in
 reduce {values=List.map (fun p -> p.value) parts}
[@@description "Cross-queue map/reduce"] [@@queue "control"]
let%universal scheduled : number -> (number,string) result = fun q -> Ok q
[@@description "Future work"] [@@execution Scheduled] [@@queue "network"]
let%universal held : number -> (number,string) result = fun q -> Ok q
[@@description "Wait for approval"] [@@execution Durable] [@@approval true] [@@queue "cpu"]
let%universal slow : number -> (number,string) result = fun q ->
 (match Sys.getenv_opt "UF_QUEUE_TEST_BLOCK" with None -> () | Some path ->
   Out_channel.with_open_text (path ^ ".started") (fun _ -> ());
   while not (Sys.file_exists path) do Unix.sleepf 0.02 done);
 Ok q
[@@description "Active work"] [@@execution Durable] [@@queue "network"] [@@retry 1] [@@idempotent]
let%universal received : number -> (number,string) result = fun q -> Ok q
[@@description "Topic delivery"] [@@execution Durable] [@@queue "cpu"]
[@@subscribe number_topic] [@@subscription "numbers.receive"]
'''


def work(queue='default'):
    return json.loads(cli('worker','--once','--queue',queue))


def stats(queue):
    return json.loads(cli('queue-stats','--queue',queue))


def counts(queue, ready, active=0, cleanup=0):
    value=stats(queue)
    assert (value['runnable'],value['running'],value['cleanup']) == (ready,active,cleanup),value
    assert value['oldest_wait_seconds'] >= 0
    return value


def claim(build, queue):
    return json.loads(sql(f"select api.uf_claim('{build}','{queue}')"))


def finish(job, value):
    return sql("select api.uf_finish('%s','%s','done','%s')" % (job['run_id'],job['lease'],json.dumps(value)))


def reject(statement):
    result=sp.run(['docker','compose','-p',PROJECT,'exec','-T','db','psql','-U','postgres',
                   '-v','ON_ERROR_STOP=1','-c',statement],capture_output=True,text=True)
    assert result.returncode != 0, result.stdout


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp);cli('init','--platform','demo');os.chdir('demo');cli('key')
    address=str(port())
    for name in ['uf.json','compose.yaml']:
        p=Path(name);p.write_text(p.read_text().replace('3392',address))
    Path('functions.ml').write_text(SOURCE)
    cli('build')
    build=json.loads(Path('.uf/events.json').read_text())['build']
    for bad in ['GPU!', '', 'x'*65]:
        Path('functions.ml').write_text(SOURCE.replace('[@@queue "gpu"]',f'[@@queue "{bad}"]'))
        assert cli('build',deny=True)
    Path('functions.ml').write_text(SOURCE);cli('build')
    try:
        compose('up','-d','--wait')
        # Existing installations migrate to the default queue, and schema reapply is safe.
        sql(Path('platform.sql').read_text());sql(Path('topics.sql').read_text())
        ops=['double','increment','reduce','chain','mapped','scheduled','held','slow','received']
        sql('insert into uf.grants values '+','.join(f"('sam','{op}','jobs:run')" for op in ops))
        pub=next(e for e in json.loads(Path('.uf/functions.json').read_text()) if e['name']=='publish_number')
        sql("insert into uf.grants values ('sam','publish_number','%s')"%pub['scope'])
        os.environ['UF_TOKEN']=cli('token')
        cli('subscriptions','activate','--subject','sam')
        ref=local('chain','--key','chain',body={'value':3})['run_id']
        counts('control',1);counts('cpu',0);counts('gpu',0)
        assert work() == {} and work('gpu') == {}
        work('control');counts('control',0);counts('cpu',1)
        assert work('gpu') == {}
        work('cpu');counts('control',1);counts('gpu',0)
        work('control');counts('gpu',1)
        assert work('cpu') == {}
        work('gpu');work('control')
        assert status(ref)['result']=={'value':7}
        assert {t['queue'] for t in status(ref)['tasks']}=={'cpu','gpu'}
        print('Control -> CPU -> control -> GPU -> control chain passed')

        ref=local('mapped','--key','map',body={'values':[3,1,2]})['run_id']
        work('control');counts('cpu',2)
        first=claim(build,'cpu');counts('cpu',1,1)
        second=claim(build,'cpu');counts('cpu',0,2)
        assert claim(build,'cpu')=={}
        counts('gpu',0)
        finish(second,{'value':second['input']['value']*2})
        counts('control',1);work('control');counts('cpu',1,1)
        work('cpu');work('control')
        finish(first,{'value':first['input']['value']*2})
        work('control');counts('gpu',1)
        work('gpu');work('control')
        assert status(ref)['result']=={'total':12,'values':[6,2,4]}
        counts('control',0);counts('cpu',0);counts('gpu',0)
        print('Map width, active counts, out-of-order completion and GPU reduction passed')

        future=int(time.time())+600
        ref=local('scheduled','--key','future','--at',str(future),body={'value':4})['run_id']
        counts('network',0);assert work('network')=={}
        sql(f"update uf.runs set due=clock_timestamp()-interval '3 seconds' where id='{ref}'")
        assert counts('network',1)['oldest_wait_seconds']>=3
        work('network');assert status(ref)['state']=='succeeded'
        ref=local('held','--key','approval',body={'value':1})['run_id']
        counts('cpu',0);cli('approve',ref);counts('cpu',1);work('cpu')
        for n in range(2):
            cli('submit','--topic','numbers','--idempotency-key',f'event-{n}','--input',json.dumps({'value':n}))
        counts('cpu',1)  # later delivery waits for its lane predecessor
        assert work('gpu')=={}
        work('cpu');counts('cpu',1);work('cpu');counts('cpu',0)
        print('Scheduled work, approvals and topic ordering excluded until eligible')

        ref=local('slow','--key','active',body={'value':1})['run_id']
        block=str(Path('release').resolve())
        proc=sp.Popen([UF,'worker','--once','--queue','network'],
            env={**os.environ,'UF_QUEUE_TEST_BLOCK':block},stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        try:
            until=time.monotonic()+10
            while not Path(block+'.started').exists():
                assert time.monotonic()<until and proc.poll() is None
                time.sleep(.03)
            counts('network',0,1)
            ticket=sql(f"select lease from uf.runs where id='{ref}'")
        finally:
            proc.kill();proc.wait()
        sql(f"update uf.runs set lease_until=clock_timestamp()-interval '1 second' where id='{ref}'")
        counts('network',1);work('network')
        assert status(ref)['state']=='succeeded'
        reject(f"select api.uf_finish('{ref}','{ticket}','done','{{}}')")
        counts('network',0)
        print('Active work retains scaling demand; lost worker recovery and fencing passed')

        ref=local('slow','--key','revoked',body={'value':1})['run_id']
        sql("delete from uf.grants where fn='slow'")
        counts('network',0,0,1);work('network');counts('network',0)
        assert sql(f"select state from uf.runs where id='{ref}'")=='failed'
        assert sql(f"set role uf_metrics; select runnable+running+cleanup from uf.queue_metrics('{build}','cpu')")=='0'
        reject('set role uf_metrics; select * from uf.runs')
        reject("set role uf_metrics; select api.uf_claim('x','cpu')")
        assert sql("select runnable from uf.queue_metrics('different-build','control')")=='0'
        print('Read-only scaler role, build isolation and revoked-work cleanup passed')
    except Exception:
        print(compose('logs','--no-color','--tail','25','db'))
        raise
    finally:
        compose('down','-v')
