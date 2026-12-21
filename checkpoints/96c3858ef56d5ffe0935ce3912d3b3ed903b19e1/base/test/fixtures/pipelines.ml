type input = { n : int; size : int } [@@topic "input"] [@@version 1]
type output = { value : int; text : string } [@@topic "output"] [@@version 1]
let%stream expand =
 Event_stream.(from input_topic |> filter (fun p -> p.n > 0)
 |> flat_map (fun p -> List.init p.n (fun i -> (i,p.size)))
 |> filter_map (fun ((_,size) as p) -> if size = -2 then None else Some p)
 |> map (fun (value,size) -> if size < 0 && value > 0 then failwith "callback" else
     {value; text = String.make (max 0 size) 'x'}) |> publish output_topic)
[@@subscription "expand"]
