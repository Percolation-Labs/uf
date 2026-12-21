
open Client
let q : estimate_input = { units = 3; price = 4 }
let submit ~key ~at ~path body =
  assert (key = "typed-client" && at = None && path = "/estimate");
  assert (body = estimate_input_to_yojson q);
  Lwt.return { status = 202; body = `Null; location = Some "/estimate?run_id=run-1" }
let resume ~path =
  assert (path = "/estimate?run_id=run-1");
  Lwt.return { status = 200; body = `Assoc ["amount",`Int 12]; location = None }
let resume_error ~path =
  assert (path = "/estimate?run_id=run-1");
  Lwt.return { status = 422; body = `Assoc ["error",`Assoc ["code",`String "Invalid_order";
    "details",`String "Invalid order"]]; location = None }
let () =
  assert (estimate_parse {status=409; body=`Assoc ["error",`String "RPC rejected"]; location=None} =
    Ok (Estimate_transport_error (409, `Assoc ["error",`String "RPC rejected"])));
  assert (estimate_parse {status=409; body=`Assoc ["code",`String "approval_declined"]; location=None} =
    Ok Estimate_declined);
  assert (estimate_parse {status=503; body=`Assoc ["error",`String "Server busy"]; location=None} =
    Ok (Estimate_transport_error (503, `Assoc ["error",`String "Server busy"])));
  let run : estimate_run = { run_id = "run-1" } in
  match Lwt.state (estimate ~submit ~resume (Estimate_submit {input=q; key="typed-client"; at=None})) with
  | Lwt.Return (Ok (Estimate_pending (pending, "queued"))) ->
      assert (pending = run);
      assert (Lwt.state (estimate ~submit ~resume (Estimate_resume run)) =
        Lwt.Return (Ok (Estimate_completed { amount = 12 })));
      assert (Lwt.state (estimate ~submit ~resume:resume_error (Estimate_resume run)) =
        Lwt.Return (Ok (Estimate_domain_error (Invalid_order "Invalid order"))))
  | _ -> failwith "typed submission failed"
