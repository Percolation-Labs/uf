# /// script
# dependencies = ["httpx", "jsonschema", "grpcio", "grpcio-tools"]
# ///
"""Pure preview and transactional bounded batch delivery on the ordinary job core."""
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
from execution import cli, compose, port, sql, PROJECT

SOURCE = '''type input = { n : int; size : int } [@@topic "input"] [@@version 1]
type output = { value : int; text : string } [@@topic "output"] [@@version 1]
let%stream expand =
 Event_stream.(from input_topic |> filter (fun p -> p.n > 0)
 |> flat_map (fun p -> List.init p.n (fun i -> (i,p.size)))
 |> filter_map (fun ((_,size) as p) -> if size = -2 then None else Some p)
 |> map (fun (value,size) -> if size < 0 && value > 0 then failwith "callback" else
     {value; text = String.make (max 0 size) 'x'}) |> publish output_topic)
[@@subscription "expand"]
'''


def preview(n, size=0, deny=False):
    return cli('preview', 'expand', body={'n': n, 'size': size}, deny=deny)


def reject(statement):
    r = sp.run(['docker','compose','-p',PROJECT,'exec','-T','db','psql',
                '-U','postgres','-v','ON_ERROR_STOP=1','-f','-'],
               input=statement,capture_output=True,text=True)
    assert r.returncode == 3, (r.returncode, r.stdout, r.stderr)
    return r.stderr


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    cli('init','--events','demo'); os.chdir('demo'); cli('key')
    Path('functions.ml').write_text(SOURCE)
    address = '127.0.0.1:' + str(port())
    for filename in ['uf.json','compose.yaml']:
        p = Path(filename); p.write_text(p.read_text().replace('127.0.0.1:3392',address))
    cli('build')
    # Local preview needs neither a running database nor a token.
    os.environ.pop('UF_TOKEN', None)
    assert json.loads(preview(0)) == {'outputs': []}
    assert [o['value'] for o in json.loads(preview(3))['outputs']] == [0,1,2]
    assert len(json.loads(preview(128))['outputs']) == 128
    assert '128' in preview(129, deny=True)
    assert json.loads(preview(3,-2)) == {'outputs': []}
    assert '128' in preview(129,-2,deny=True)
    assert '8 KiB' in preview(1,8192,deny=True)
    assert '64 KiB' in preview(100,1000,deny=True)
    assert 'callback failed' in preview(2,-1,deny=True)
    assert 'Invalid arguments' in cli('preview','expand',body={'n':'wrong'},deny=True)
    for bad, message in [
        (SOURCE.replace('publish output_topic','publish input_topic'),'Error'),
        (SOURCE.replace('[@@subscription "expand"]',''),'subscription'),
        (SOURCE + '\n[@@emit output_topic]','Unsupported pipeline attribute'),
        (SOURCE.replace('publish output_topic','map (fun _ -> {n=1;size=0}) |> publish input_topic'),'Cyclic')]:
        Path('functions.ml').write_text(bad)
        assert message in cli('build',deny=True)
    Path('functions.ml').write_text(SOURCE); cli('build')
    manifest = json.loads(Path('.uf/events.json').read_text())
    sub = manifest['subscriptions'][0]
    assert sub['batch'] and sub['pipeline'] == ['from','filter','flat_map','filter_map','map','publish']
    assert all(f['name'] != 'expand' for f in json.loads(Path('.uf/functions.json').read_text()))
    try:
        compose('up','-d','--wait')
        sql("insert into uf.grants values ('sam','publish_input','topic:input:publish'),"
            "('consumer','expand','pipeline:expand'),('consumer','publish_output','topic:output:publish')")
        # Migration is repeatable, including an existing subscriptions table.
        sql(Path('topics.sql').read_text())
        cli('subscriptions','activate','--subject','consumer')
        os.environ['UF_TOKEN'] = cli('token')
        def publish(key,n):
            return cli('submit','--topic','input','--idempotency-key',key,
                       '--input',json.dumps({'n':n,'size':0}))
        publish('one',3)
        assert publish('one',3) == publish('one',3)
        job = json.loads(sql("select api.uf_claim('%s')" % manifest['build']))
        publisher = next(t for t in manifest['topics'] if t['topic']['name']=='output')
        values = json.loads(preview(3))['outputs']
        outputs = [dict(publisher,payload=v) for v in values]
        def finish(batch):
            return "select api.uf_finish('%s','%s','done','%s','%s')" % (
                job['run_id'],job['lease'],json.dumps({'outputs':values}),json.dumps(batch))
        # Fail on the second staged output: even the first output must roll back.
        sql("""create function uf.fail_output() returns trigger language plpgsql as $$
          begin if new.topic='output' and new.payload->>'value'='1' then
            raise exception 'injected failure';end if;return new;end $$;
          create trigger fail_output before insert on uf.publications
            for each row execute function uf.fail_output()""")
        assert 'injected failure' in reject(finish(outputs))
        assert sql("select count(*) from uf.publications where topic='output'") == '0'
        assert sql("select completed from uf.lanes where id='expand'") == '0'
        assert sql("select state from uf.runs where id='%s'" % job['run_id']) == 'running'
        sql('drop trigger fail_output on uf.publications;drop function uf.fail_output()')
        # Database enforces batch bounds even when bypassing the compiled worker.
        reject(finish(outputs * 43))
        reject(finish([dict(publisher,payload={'value':n,'text':'x'*1000}) for n in range(100)]))
        assert sql("select count(*) from uf.publications where topic='output'") == '0'
        assert json.loads(sql(finish(outputs)))['state'] == 'succeeded'
        reject(finish(outputs))  # stale completion cannot publish again
        assert sql("select string_agg(payload->>'value',',' order by position) from uf.publications where topic='output'") == '0,1,2'
        assert sql("select count(distinct request_key) from uf.publications where topic='output'") == '3'
        assert sql("select count(*) from uf.publications where topic='output' and cause is not null") == '3'
        publish('zero',0); result = cli('worker','--once')
        assert sql("select completed from uf.lanes where id='expand'") == '2', (result,cli('subscriptions'))
        publish('two',2); cli('worker','--once')
        assert sql("select count(*) from uf.publications where topic='output'") == '5'
        before = cli('subscriptions'); preview(4)
        assert cli('subscriptions') == before
        assert sql("select count(*) from uf.publications where topic='output'") == '5'
        publish('redelivery',2)
        lost = json.loads(sql("select api.uf_claim('%s')" % manifest['build']))
        sql("update uf.runs set lease_until=clock_timestamp()-interval '1 second' where id='%s'" % lost['run_id'])
        cli('worker','--once')  # expire and park the lost attempt
        cli('retry',lost['run_id']); cli('worker','--once')
        assert sql("select count(*) from uf.publications where topic='output'") == '7'
        assert sql("select completed from uf.lanes where id='expand'") == '4'
        print('Pure pipelines: preview, type checks, bounds, atomic batches, ordering and idempotency passed')
    finally:
        compose('down','-v')
