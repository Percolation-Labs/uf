type reading = { sensor_id : string; temp_c : int; valid_from_ms : int }
[@@topic "sensors.readings"] [@@version 1]

type stored = { recorded : string }

let%universal remember : reading -> (stored, string) result Lwt.t =
 fun reading ->
  Lwt.map
    (Result.map (fun () -> { recorded = reading.sensor_id }))
    (Recollect.record reading_topic ~entity_type:"sensor.temp"
       ~key:(fun reading -> reading.sensor_id)
       ~valid_from:(fun reading -> Int64.of_int reading.valid_from_ms)
       reading)
[@@description "Store a typed reading in Recollect with delivery-safe retries."]
[@@scope "memory:write"]
[@@execution Durable]
[@@retry 3]
[@@idempotent]
[@@exposure Internal]
[@@subscribe reading_topic]
[@@subscription "memory.readings"]
