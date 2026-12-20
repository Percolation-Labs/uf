# /// script
# dependencies = ["httpx", "jsonschema", "grpcio-tools"]
# ///
"""Durable lanes, publication fan-out, completion atomicity and embedded consumers."""
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
import sys

import grpc
import httpx
from execution import cli, compose, port, sql, UF

ROOT = Path(__file__).resolve().parents[1]


def wait(predicate, seconds=15):
    until = time.monotonic() + seconds
    while not predicate():
        assert time.monotonic() < until, "condition timed out"
        time.sleep(.05)


def publish(key, cents=12000):
    return json.loads(cli("submit", "--topic", "payments.received", "--idempotency-key", key,
                          "--input", json.dumps({"payment_id": key, "cents": cents})))


def subscriptions():
    return {s["name"]: s for s in json.loads(cli("subscriptions"))}


def drained():
    return all(s["lag"] == "0" for s in subscriptions().values())


def server(consumers):
    address = port()
    proc = sp.Popen([UF,"serve","--port",str(address),"--consumers",str(consumers)],
                    stdout=sp.DEVNULL,stderr=sp.DEVNULL)
    def ready():
        assert proc.poll() is None, "server exited"
        try:
            return httpx.get(f"http://127.0.0.1:{address}/docs").status_code == 200
        except httpx.ConnectError:
            return False
    wait(ready)
    return proc,address


def stop(proc):
    proc.terminate()
    try:
        proc.wait(timeout=8)
    except sp.TimeoutExpired:
        proc.kill(); proc.wait()
        raise
    assert proc.returncode == 0, proc.returncode


def check_builds(source):
    original = source.read_text().replace(' fun p -> if p.cents', ' fun p ->\n  if p.payment_id = "hold" then (\n    Out_channel.with_open_text "held" (fun _ -> ());\n    while not (Sys.file_exists "release") do Unix.sleepf 0.02 done);\n  if p.cents')
    original = original.replace('payment_ref = p.payment_id',
        '''payment_ref = (if p.payment_id = "huge" then String.make 9000 'x' else p.payment_id)''')
    original = original.replace(' fun p -> Ok { recorded',
        ' fun p -> if p.payment_id = "stress" then Unix.sleepf 0.1; Ok { recorded')
    original = original.replace("cents : int }", "cents : int; run_id : string option }", 1)
    for bad, diagnostic in [
        (original.replace("@@subscribe payment_topic", "@@subscribe recorded_topic", 1), "Topic.t"),
        (original.replace('"audit.record"', '"ledger.record"'), "Duplicate subscription"),
        (original.replace("@@execution Durable", "@@execution Immediate", 1), "requires Durable"),
    ]:
        source.write_text(bad)
        assert diagnostic in cli("build",deny=True)
    source.write_text(original)
    cli("build")
    sp.run([os.environ.get("UF_TSC","tsc"),"--noEmit","--strict","--target","ES2023",
            "--module","ESNext","--moduleResolution","bundler",".uf/client.ts"],check=True)
    Path('baseline-events.json').write_text(Path('.uf/events.json').read_text())
    cli('diff','baseline-events.json')
    source.write_text(original.replace('"audit.record"','"audit.renamed"'))
    cli('build')
    cli('diff','baseline-events.json',deny=True)
    source.write_text('[@@@policy Policy.protocols [Http]]\n'+original)
    cli('build')
    assert all(e['protocols']==['http'] for e in json.loads(Path('.uf/functions.json').read_text()))
    assert not json.loads(Path('.uf/mcp.json').read_text())
    source.write_text(original)
    cli('build')
    print("Typed topic mismatch, duplicate identities and execution checks passed")


def exercise():
    check_builds(Path("functions.ml"))
    os.environ["UF_TOKEN"] = cli("token")
    assert len(json.loads(cli("topics"))) == 2
    cli("subscriptions","activate","--subject","consumer")
    before = subscriptions()
    first = publish("one")
    with ThreadPoolExecutor(8) as pool:
        assert all(r == first for r in pool.map(lambda _: publish("one"),range(16)))
    assert "409" in cli("submit","--topic","payments.received","--idempotency-key","one",
        "--input",'{"payment_id":"changed","cents":1}',deny=True)
    assert sql("select count(*) from uf.deliveries") == "2"
    assert "422" in cli("submit","--topic","payments.received","--idempotency-key","oversize",
        "--input",json.dumps({"payment_id":"x"*9000,"cents":1}),deny=True)
    assert sql("select count(*) from uf.publications") == "1"
    # No consumers is the default: serving alone never advances the queue.
    proc,address = server(0)
    try:
        time.sleep(.6)
        assert subscriptions()["ledger.record"]["completed"] == before["ledger.record"]["completed"]
        headers={"Authorization":"Bearer "+os.environ["UF_TOKEN"]}
        with httpx.Client(base_url=f"http://127.0.0.1:{address}",headers=headers) as http:
            assert http.post('/publish_payment',json={"payment_id":"no-key","cents":1}).status_code==400
            response=http.post('/mcp',json={"jsonrpc":"2.0","id":1,"method":"tools/call",
                "params":{"name":"publish_payment","arguments":{"payment_id":"mcp","cents":1,"run_id":"source-job","idempotency_key":"mcp"}}})
            assert not response.json()["result"].get("isError",False),response.text
            denied=http.post('/publish_payment',headers={"Authorization":"Bearer "+cli("token","visitor")},
                             json={"payment_id":"bad","cents":1})
            assert denied.status_code==403
        sp.run([sys.executable,"-m","grpc_tools.protoc","-I.uf","--python_out=.",".uf/uf.proto"],check=True)
        sys.path.insert(0,str(Path.cwd()))
        import uf_pb2 as pb
        with grpc.insecure_channel(f"127.0.0.1:{address+1}") as channel:
            request=pb.Publish_paymentRequest()
            request.submit.input.payment_id="grpc";request.submit.input.cents=1
            request.submit.idempotency_key="grpc"
            raw=channel.unary_unary('/uf.v1.Functions/Publish_payment')(
                request.SerializeToString(),metadata=[('authorization','Bearer '+os.environ['UF_TOKEN'])],timeout=5)
            assert pb.Publish_paymentResponse.FromString(raw).completed.event_id
    finally:
        stop(proc)
    # A missing output fails inside the completion transaction: no state moves.
    build=json.loads(Path('.uf/functions.json').read_text())
    job=json.loads(sql("select api.uf_claim('"+json.loads(cli('subscriptions'))[0]['build']+"')"))
    if job['operation']=='audit':
        sql("select api.uf_finish('%s','%s','done','{\"recorded\":\"one\"}')"%(job['run_id'],job['lease']))
        job=json.loads(sql("select api.uf_claim('"+subscriptions()['ledger.record']['build']+"')"))
    assert job['operation']=='record',job
    rejected=sp.run(['docker','compose','-p',__import__('execution').PROJECT,'exec','-T','db','psql',
        '-v','ON_ERROR_STOP=1','-v','VERBOSITY=verbose','-U','postgres','-c',"select api.uf_finish('%s','%s','done','{}')"%(job['run_id'],job['lease'])],capture_output=True,text=True)
    assert rejected.returncode!=0 and 'PT422' in rejected.stderr,rejected.stderr
    assert sql("select state from uf.runs where id='%s'"%job['run_id'])=='running'
    assert sql("select count(*) from uf.publications where topic='payments.recorded'")=='0'
    # Force a fault AFTER output staging, at the final run update.
    sql("""create function uf.fail_completion() returns trigger language plpgsql as $$
        begin if new.state='succeeded' and new.lane='ledger.record' then
          raise exception 'injected completion failure';end if;return new;end $$;
        create trigger fail_completion before update on uf.runs
        for each row execute function uf.fail_completion()""")
    output=next(e for e in build if e['name']=='publish_recorded')
    value={"payment_ref":"one","amount":12000}
    outputs=[{"topic":output['topic'],"publisher":output['name'],"scope":output['scope'],"payload":value}]
    statement="select api.uf_finish('%s','%s','done','%s','%s')"%(job['run_id'],job['lease'],json.dumps(value),json.dumps(outputs))
    failed=sp.run(['docker','compose','-p',__import__('execution').PROJECT,'exec','-T','db','psql',
        '-v','ON_ERROR_STOP=1','-U','postgres','-c',statement],capture_output=True,text=True)
    assert failed.returncode!=0 and 'injected completion failure' in failed.stderr,failed.stderr
    assert sql("select count(*) from uf.publications where topic='payments.recorded'")=='0'
    assert subscriptions()['ledger.record']['completed']=='0'
    assert sql("select state from uf.runs where id='%s'"%job['run_id'])=='running'
    sql('drop trigger fail_completion on uf.runs;drop function uf.fail_completion()')
    # Recover the same job explicitly after its lost lease expires and is parked.
    sql("update uf.runs set lease_until=clock_timestamp()-interval '1 second' where id='%s'"%job['run_id'])
    proc,address=server(2)
    second,_=server(2)
    try:
        wait(lambda: subscriptions()['ledger.record']['head']['state']=='failed')
        cli('retry',job['run_id'])
        wait(drained)
        assert sql("select count(*) from uf.publications where topic='payments.recorded'")=='3'
        assert sql("select count(*) from uf.deliveries")=='6'
        completed=subscriptions()['ledger.record']['completed']
        cli('subscriptions','activate','--subject','consumer')
        assert subscriptions()['ledger.record']['completed']==completed
        publish('negative',-1);publish('after')
        wait(lambda: subscriptions()['ledger.record']['head']['state']=='rejected')
        wait(lambda: subscriptions()['audit.record']['lag']=='0')
        head=subscriptions()['ledger.record']['head']
        assert head['domain_error']=={'error':'Negative payment'} and head['event_id']
        parked=head['run_id']
        cli('skip',parked)
        wait(drained)
        assert sql("select count(*) from uf.publications where topic='payments.recorded'")=='4'
        # Output grant revocation parks only that consumer; the publisher still succeeds.
        sql("delete from uf.grants where subject='consumer' and fn='publish_recorded'")
        publish('revoked')
        wait(lambda: subscriptions()['ledger.record']['head']['state']=='failed')
        wait(lambda: subscriptions()['audit.record']['lag']=='0')
        assert subscriptions()['ledger.record']['head']['error']=='revoked'
        sql("insert into uf.grants values('consumer','publish_recorded','topic:payments.recorded:publish')")
        cli('retry',subscriptions()['ledger.record']['head']['run_id'])
        wait(drained)
        publish('huge');publish('after-huge')
        wait(lambda: subscriptions()['ledger.record']['head']['state']=='failed')
        assert subscriptions()['ledger.record']['head']['error']=='output_rejected'
        assert proc.poll() is None and second.poll() is None
        cli('skip',subscriptions()['ledger.record']['head']['run_id'])
        wait(drained)
    finally:
        stop(proc);stop(second)
    # A server stops claiming on SIGTERM, drains its active handler, then exits.
    publish('hold')
    proc,_=server(1)
    try:
        wait(lambda: Path('held').exists())
        publish('drain-next')
        proc.terminate();time.sleep(.2)
        assert proc.poll() is None, 'server abandoned in-flight work'
        Path('release').touch()
        assert proc.wait(timeout=8)==0
        assert subscriptions()['ledger.record']['head']['state']=='queued'
    finally:
        Path('release').touch()
        if proc.poll() is None: stop(proc)
    proc,_=server(2)
    try: wait(drained)
    finally: stop(proc)
    # More consumers than blocking slots must defer admission, not exhaust retries.
    build_id=subscriptions()['audit.record']['build']
    sql("""select api.uf_submit(jsonb_build_object('subject','consumer','expires',253402300799,
      'operation','audit','key','stress-'||n,'build','%s','required','{"audit":"audit:write"}'::jsonb,
      'args','{"payment_id":"stress","cents":1}'::jsonb,'retry',0,'approval',false))
      from generate_series(1,24) n"""%build_id)
    proc,_=server(32)
    try:
        wait(lambda: sql("select count(*) from uf.runs where request_key like 'stress-%%' and state='succeeded'")=='24')
        assert sql("select max(attempts) from uf.runs where request_key like 'stress-%%'")=='1'
    finally: stop(proc)
    cli('subscriptions','retire','audit.record')
    assert not subscriptions()['audit.record']['active']
    print("Publication replay, protocol adapters, atomic completion, competing pools, ordering, skip, revocation and recovery passed")


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    cli('init','--events','demo');os.chdir('demo');cli('key')
    rest='http://127.0.0.1:'+str(port())
    for filename in ['uf.json','compose.yaml']:
        p=Path(filename);p.write_text(p.read_text().replace('http://127.0.0.1:3392',rest).replace('127.0.0.1:3392',rest[7:]))
    core=Path('platform.sql').read_text()
    adapter=Path('topics.sql').read_text()
    # Start from the previous durable schema, with a real accepted job.
    Path('platform.sql').write_bytes(sp.check_output(['git','show','HEAD:examples/platform/platform.sql'],cwd=ROOT))
    compose_file=Path('compose.yaml')
    compose_file.write_text('\n'.join(line for line in compose_file.read_text().splitlines() if './topics.sql:' not in line)+'\n')
    try:
        compose('up','-d','--wait')
        legacy=json.loads(sql("""select api.uf_submit('{"subject":"sam","expires":253402300799,
            "operation":"quote","key":"upgrade","build":"old","required":{"quote":"quote:read"},
            "args":{"units":1,"price":2},"retry":0,"approval":false}')"""))
        sql(core);sql(adapter)
        old_job=json.loads(sql("select api.uf_claim('old')"))
        assert old_job['run_id']==legacy['run_id']
        completed=json.loads(sql("select api.uf_finish('%s','%s','done','{\"amount\":2}')"%(old_job['run_id'],old_job['lease'])))
        assert completed['state']=='succeeded'
        Path('platform.sql').write_text(core)
        # Schema installation is repeatable and reloads PostgREST without dropping jobs.
        sql(Path('platform.sql').read_text());sql(Path('topics.sql').read_text())
        exercise()
    except Exception:
        print(sql("select jsonb_agg(to_jsonb(r)-'context') from uf.runs r where state<>'succeeded'"))
        print(sql("select jsonb_agg(l) from uf.lanes l"))
        print(compose('logs','--no-color','--tail','60','db'))
        raise
    finally:
        compose('down','-v')
