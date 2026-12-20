# /// script
# dependencies = ["httpx", "jsonschema", "grpcio", "grpcio-tools", "protobuf"]
# ///
"""OTLP context across transports, jobs, DAG joins, topic chains and retries."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import grpc
import httpx
from execution import UF, cli, compose, local, port, sql, status, work

EXTRA = '''
type signal = { value : int } [@@topic "signals"] [@@version 1]
type recorded = { recorded : int } [@@topic "records"] [@@version 1]
let%universal echo : signal -> (signal,string) result = fun q -> Ok q
[@@description "Immediate trace"]
let%universal receive : signal -> (recorded,string) result = fun q -> Ok {recorded=q.value}
[@@description "First topic consumer"] [@@execution Durable]
[@@subscribe signal_topic] [@@subscription "signals.record"] [@@emit recorded_topic]
let%universal ack : recorded -> (recorded,string) result = fun q -> Ok q
[@@description "Second topic consumer"] [@@execution Durable]
[@@subscribe recorded_topic] [@@subscription "records.ack"]
let%universal flaky : signal -> (signal,string) result = fun q ->
 if Sys.file_exists "retried" then Ok q else
 (Out_channel.with_open_text "retried" (fun _ -> ()); failwith "private-failure")
[@@description "One transient failure"] [@@exposure Internal] [@@retry 1] [@@idempotent]
let%workflow retrying : signal -> signal Workflow.t = fun q -> flaky q
[@@description "Retry a child"]
'''

class Collector(BaseHTTPRequestHandler):
    spans=[]
    metrics=[]
    def log_message(self,*args): pass
    def do_POST(self):
        doc=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        if self.path=='/v1/traces':
            for resource in doc['resourceSpans']:
                for scope in resource['scopeSpans']:
                    Collector.spans.extend(scope['spans'])
        elif self.path=='/v1/metrics':
            for resource in doc['resourceMetrics']:
                for scope in resource['scopeMetrics']:
                    Collector.metrics.extend(scope['metrics'])
        self.send_response(200);self.end_headers();self.wfile.write(b'{}')

def wait(predicate):
    deadline=time.monotonic()+15
    while not predicate():
        assert time.monotonic()<deadline, 'telemetry timeout'
        time.sleep(.03)

def attributes(span):
    return {a['key']:a['value']['stringValue'] for a in span['attributes']}

def drain(ref):
    for _ in range(25):
        if status(ref)['state'] in ('succeeded','failed'):return status(ref)
        work()
        sql(f"update uf.tasks set due=clock_timestamp() where run_id='{ref}' and state='queued'")
    raise AssertionError('workflow stalled')

with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp);cli('init','--workflows','demo');os.chdir('demo');cli('key')
    address=str(port())
    for name in ['uf.json','compose.yaml']:
        p=Path(name);p.write_text(p.read_text().replace('3392',address))
    p=Path('functions.ml');p.write_text(p.read_text()+EXTRA);cli('build')
    collector=ThreadingHTTPServer(('127.0.0.1',0),Collector)
    threading.Thread(target=collector.serve_forever,daemon=True).start()
    os.environ['OTEL_EXPORTER_OTLP_ENDPOINT']=f'http://127.0.0.1:{collector.server_port}'
    os.environ['OTEL_SERVICE_NAME']='uf-telemetry-test'
    server=None
    try:
        compose('up','-d','--wait')
        manifest=json.loads(Path('.uf/events.json').read_text())
        grants={row['name']:row['scope'] for row in json.loads(Path('.uf/functions.json').read_text())}
        grants['flaky']='reports:run'
        for subscription in manifest['subscriptions']:grants.update(subscription['required'])
        sql('insert into uf.grants values '+','.join(f"('sam','{name}','{scope}')" for name,scope in grants.items())+
            ' on conflict(subject,fn) do update set scope=excluded.scope')
        os.environ['UF_TOKEN']=cli('token');cli('subscriptions','activate','--subject','sam')
        address=port()
        server=sp.Popen([UF,'serve','--port',str(address)],stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        def ready():
            assert server.poll() is None
            try:return httpx.get(f'http://127.0.0.1:{address}/docs').status_code==200
            except httpx.ConnectError:return False
        wait(ready)
        trace='1234567890abcdef1234567890abcdef'
        parent='0123456789abcdef'
        header={'Authorization':'Bearer '+os.environ['UF_TOKEN'],'traceparent':f'00-{trace}-{parent}-01'}
        base=f'http://127.0.0.1:{address}'
        assert httpx.post(base+'/echo',json={'value':918273},headers=header).status_code==200
        wait(lambda:any(s['name']=='uf.echo' for s in Collector.spans))
        immediate=next(s for s in Collector.spans if s['name']=='uf.echo')
        assert immediate['traceId']==trace and immediate['parentSpanId']==parent
        assert immediate['status']['code']==1

        reply=httpx.post(base+'/report',json={'amounts':[3,1,2],'strict':True},
                         headers={**header,'Idempotency-Key':'dag'})
        assert reply.status_code==202,reply.text
        ref=reply.headers['location'].split('run_id=')[-1]
        assert drain(ref)['result']['total']==6
        spans=[s for s in Collector.spans if attributes(s).get('uf.run_id')==ref]
        assert spans and all(s['traceId']==trace for s in spans)
        attempts=[s for s in spans if attributes(s).get('uf.execution')=='attempt']
        leaf_ids={s['spanId'] for s in attempts if attributes(s).get('uf.node')}
        assert len(leaf_ids)==5
        assert any(s['name']=='uf.coordinate report [default] attempt 1' for s in attempts)
        assert any(s['name']=='uf.task summarise [default] attempt 1' for s in attempts)
        assert any(len({link['spanId'] for link in s.get('links',[])} & leaf_ids)>=4 for s in attempts)
        assert any(attributes(s).get('uf.task')=='summarise' for s in attempts)
        assert all(s['parentSpanId'] for s in attempts)
        print('HTTP context, durable task parents and DAG fan-in links passed')

        before={s['spanId'] for s in Collector.spans}
        event=httpx.post(base+'/publish_signal',json={'value':8},headers={**header,'Idempotency-Key':'event'}).json()
        work();work()
        jobs=[s for s in Collector.spans if s['spanId'] not in before and attributes(s).get('uf.execution')=='attempt']
        assert {attributes(s)['uf.operation'] for s in jobs}=={'receive','ack'}
        assert all(s['traceId']==trace for s in jobs)
        receiving=next(s for s in jobs if attributes(s)['uf.operation']=='receive')
        ack=next(s for s in jobs if attributes(s)['uf.operation']=='ack')
        assert ack['parentSpanId']==receiving['spanId']
        assert receiving['name']=='uf.consume receive [default] attempt 1'
        assert ack['name']=='uf.consume ack [default] attempt 1'
        assert attributes(receiving)['uf.event_id']==event['event_id']
        print('Persisted topic context and chained delivery spans passed')

        ref=local('retrying','--key','retry',body={'value':7})['run_id']
        assert drain(ref)['result']=={'value':7}
        attempts=[s for s in Collector.spans if attributes(s).get('uf.run_id')==ref and attributes(s).get('uf.node')]
        assert len(attempts)==2 and {attributes(s)['uf.attempt'] for s in attempts}=={'1','2'}
        assert {s['name'] for s in attempts}=={'uf.task flaky [default] attempt 1','uf.task flaky [default] attempt 2'}
        assert len({s['spanId'] for s in attempts})==2 and len({s['traceId'] for s in attempts})==1
        assert {s['status']['code'] for s in attempts}=={1,2}

        sp.run([sys.executable,'-m','grpc_tools.protoc','-I','.uf','--python_out=.', '.uf/uf.proto'],check=True)
        sys.path.insert(0,str(Path.cwd()));import uf_pb2
        with grpc.insecure_channel(f'127.0.0.1:{address+1}') as channel:
            rpc=channel.unary_unary('/uf.v1.Functions/Echo',request_serializer=uf_pb2.EchoRequest.SerializeToString,
                                   response_deserializer=uf_pb2.EchoResponse.FromString)
            request=uf_pb2.EchoRequest();request.submit.input.value=2
            rpc(request,
                metadata=(('authorization',header['Authorization']),('traceparent',f'00-{trace}-{parent}-01')))
        wait(lambda:len([s for s in Collector.spans if s['name']=='uf.echo'])==2)
        assert all(s['traceId']==trace for s in Collector.spans if s['name']=='uf.echo')
        message={'jsonrpc':'2.0','id':1,'method':'tools/call','params':{'name':'echo','arguments':{'value':3}}}
        assert httpx.post(base+'/mcp',json=message,headers=header).status_code==200
        wait(lambda:len([s for s in Collector.spans if s['name']=='uf.echo'])==3)
        assert all(s['traceId']==trace for s in Collector.spans if s['name']=='uf.echo')
        unsampled='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        assert httpx.post(base+'/echo',json={'value':1},headers={**header,'traceparent':f'00-{unsampled}-{parent}-00'}).status_code==200
        assert httpx.post(base+'/echo',json={'value':1},headers={**header,'traceparent':'invalid'}).status_code==200
        wait(lambda:len([s for s in Collector.spans if s['name']=='uf.echo'])==4)
        assert not any(s['traceId']==unsampled for s in Collector.spans)
        cli('observe','--once')
        assert {m['name'] for m in Collector.metrics}=={'uf.queue.runnable','uf.queue.running','uf.queue.cleanup','uf.queue.oldest_wait_seconds'}
        assert all(m['gauge']['dataPoints'][0]['asDouble']==0 for m in Collector.metrics)
        assert all(len(s['traceId'])==32 and len(s['spanId'])==16 for s in Collector.spans)
        serial=json.dumps(Collector.spans)
        assert 'private-failure' not in serial and '918273' not in serial and 'eyJ' not in serial and 'amounts' not in serial
        os.environ['OTEL_EXPORTER_OTLP_ENDPOINT']='http://127.0.0.1:1'
        assert local('echo',body={'value':5})=={'value':5}
        print('Retries, gRPC/MCP context, unsampled/invalid parents, metrics and exporter isolation passed')
    except Exception:
        print(compose('logs','--no-color','--tail','15','db'))
        raise
    finally:
        if server:
            server.terminate()
            try:server.wait(timeout=8)
            except sp.TimeoutExpired:server.kill();server.wait();raise
        collector.shutdown();collector.server_close()
        compose('down','-v')
