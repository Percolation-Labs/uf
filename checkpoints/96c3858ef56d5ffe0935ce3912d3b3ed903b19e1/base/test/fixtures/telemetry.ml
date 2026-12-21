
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
