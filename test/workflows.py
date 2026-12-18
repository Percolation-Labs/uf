# /// script
# requires-python = ">=3.11"
# dependencies = ["httpx"]
# ///
"""Exercise generated OCaml workflow plans against disposable PostgreSQL."""

import json
import os
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from execution import cli, compose, local, port, sql, status, work

EXTRA = """
type ordered = { values : int list }

let%universal unstable : line -> (line, string) result =
 fun _ -> failwith "private"
[@@description "Always throws."]
[@@exposure Internal]
[@@scope "external:read"]
[@@retry 1]
[@@idempotent]

let%workflow fallback : line -> line Workflow.t =
 fun q ->
   Workflow.recover (unstable q) ~with_:(function
    | Workflow.Exhausted -> price {amount=0}
    | _ -> price q)
[@@description "Recover after retry exhaustion."]

let%workflow ordered : batch -> ordered Workflow.t =
 fun b ->
   let* lines = Workflow.map ~concurrency:2 price (List.map (fun amount -> {amount}) b.amounts) in
   Workflow.return {values=List.map (fun item -> item.amount) lines}
[@@description "Check ordered collection."]

let%workflow diamond : line -> line Workflow.t =
 fun q ->
   let* seed = price q in
   let* a = (let* first = price seed in price {amount=first.amount + 1})
   and* b = price {amount=seed.amount * 2} in
   match a.amount > b.amount with
   | true -> price a
   | false -> price b
[@@description "Unequal branch lengths and a data-dependent join."]
"""


def submit(key, amounts, strict=False, name="report"):
    return local(name, "--key", key, body={"amounts": amounts, "strict": strict})["run_id"]


def drain(ref):
    for _ in range(36):
        state = status(ref)
        if state["state"] in ("succeeded", "failed"):
            return state
        assert work().get("run_id") == ref, state
    raise AssertionError("stalled graph")


def claim(ref):
    return json.loads(sql(f"select api.uf_claim(build) from uf.runs where id='{ref}'"))


def finish(job, value, outcome="done"):
    data = json.dumps(value)
    return json.loads(
        sql(f"""select api.uf_finish('{job["run_id"]}','{job["lease"]}',
          '{outcome}','{data}'::jsonb)""")
    )


def expired(job):
    sql(f"""update uf.tasks set lease_until=now() where lease='{job["lease"]}'""")


def stale(job):
    sql(f"""do $$ begin
        perform api.uf_finish('{job["run_id"]}','{job["lease"]}','done','{{}}');
        raise exception 'accepted stale result';
        exception when sqlstate 'PT409' then null;end $$;""")


def replay():
    ref = submit("order", [7, 4, 1], True, "ordered")
    assert submit("order", [7, 4, 1], True, "ordered") == ref
    work()
    first, second = claim(ref), claim(ref)
    assert first["node"] != second["node"] and claim(ref) == {}
    finish(second, second["input"])
    plan = claim(ref)
    expired(first)
    # Planner snapshot contains the committed sibling and the expired attempt.
    finish(plan, {"revision": plan["step"], "tasks": []}, "expand")
    retry = claim(ref)
    assert retry["node"] == first["node"] and retry["lease"] != first["lease"]
    stale(first)
    finish(retry, retry["input"])
    result = drain(ref)
    assert result["result"] == {"values": [7, 4, 1]}
    assert sorted(t["attempts"] for t in result["tasks"]) == [1, 1, 2]
    print("Lease fencing, two-slot map, ordered fan-in and selective retry passed")


def overlap():
    ref = submit("race", [3, 7], True, "ordered")
    work()
    a, b = claim(ref), claim(ref)
    finish(a, a["input"])
    snapshot = claim(ref)
    finish(b, b["input"])
    receipt = finish(snapshot, {"revision": snapshot["step"], "tasks": []}, "expand")
    assert receipt["state"] == "queued"
    assert drain(ref)["result"] == {"values": [3, 7]}
    stale(b)
    print("Sibling completion racing an older planner snapshot passed")


def outcomes():
    assert drain(submit("empty", []))["result"] == {"count": 0, "rejected": 0, "total": 0}
    strict = drain(submit("strict", [4, -1], True))
    assert strict["state"] == "failed" and strict["error"] == "rejected_input"
    assert not any(t["operation"] == "summarise" for t in strict["tasks"])
    assert drain(submit("overflow", [2**62 - 1] * 3))["error"] == "rejected_input"
    assert drain(submit("large", [1] * 129))["error"] == "invalid_plan"
    ref = submit("partial", [2, 4, -3, 6])
    work()
    with ThreadPoolExecutor(4) as pool:
        for _ in range(15):
            list(pool.map(lambda _: work(), range(4)))
            if status(ref)["state"] == "succeeded":
                break
    result = status(ref)
    assert result["result"] == {"total": 12, "count": 4, "rejected": 1}, result
    joins = [t for t in result["tasks"] if t["operation"] == "summarise"]
    assert len(joins) == 1 and len(joins[0]["depends_on"]) == 5
    assert result["diagram"].count("-->") == 5 and result["history"]
    assert all(t["attempts"] == 1 for t in result["tasks"])
    ref = local("diamond", "--key", "nested", body={"amount": 3})["run_id"]
    diamond = drain(ref)
    assert diamond["result"] == {"amount": 6} and len(diamond["tasks"]) == 5
    print("Empty, partial, strict, bounded, concurrent map, diamond and diagram passed")


def recovery():
    full = os.environ["UF_TOKEN"]
    os.environ["UF_TOKEN"] = cli("token", "--scopes", "reports:run")
    assert "403" in cli("call", "fallback", "--key", "forbidden", body={"amount": 4}, deny=True)
    os.environ["UF_TOKEN"] = full
    ref = local("fallback", "--key", "recover", body={"amount": 4})["run_id"]
    work()
    work()
    sql(f"update uf.tasks set due=now() where run_id='{ref}'")
    result = drain(ref)
    assert result["result"] == {"amount": 0}
    assert sorted(t["attempts"] for t in result["tasks"]) == [1, 2]
    assert "private" not in json.dumps(result)
    ref = submit("revoke", [2, 5])
    work()
    job = claim(ref)
    sql("delete from uf.grants where fn='price'")
    assert finish(job, job["input"])["state"] == "failed"
    assert "403" in cli("status", ref, deny=True)
    assert sql(f"select count(*) from uf.tasks where run_id='{ref}' and state<>'cancelled'") == "0"
    print("Recovery branch, grant union and revocation during execution passed")


def main():
    cli("init", "--workflows", "demo")
    os.chdir("demo")
    address = str(port())
    for file in ("uf.json", "compose.yaml"):
        path = Path(file)
        path.write_text(path.read_text().replace("3392", address))
    cli("key")
    try:
        compose("up", "-d", "--wait")
        sql("""insert into uf.grants values ('sam','unstable','external:read reports:run'),
          ('sam','fallback','reports:run'),('sam','ordered','reports:run'),('sam','diamond','reports:run')""")
        source = Path("functions.ml")
        original = source.read_text()
        source.write_text(original.replace("count_lines b in", "count_lines items in"))
        assert "Error" in cli("build", deny=True)
        source.write_text(original + EXTRA)
        cli("build")
        os.environ["UF_TOKEN"] = cli("token")
        assert "report" in cli("check")
        assert drain(submit("sample", [2, 4, -3, 6]))["result"]["total"] == 12
        replay()
        overlap()
        outcomes()
        recovery()
    finally:
        compose("down", "-v")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        main()
