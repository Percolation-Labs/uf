type priority = Normal | Urgent
type address = { city : string; postcode : string }
type item = { sku : string; quantity : int }

type order = {
  customer : string;
  delivery : address;
  items : item list;
  priority : priority;
  notes : string option;
}

type receipt = {
  units : int;
  priority : priority;
  destination : address;
  note : string option;
}

type order_error =
  | Empty_order
  | Invalid_quantity of string
  | Insufficient_stock of string

let%universal preview : order -> (receipt, order_error) result =
 fun q ->
  match q.items with
  | [] -> Error Empty_order
  | items ->
      let rec count n = function
        | [] ->
            Ok
              {
                units = n;
                priority = q.priority;
                destination = q.delivery;
                note = q.notes;
              }
        | item :: _ when item.quantity < 1 -> Error (Invalid_quantity item.sku)
        | item :: _ when item.quantity > 10 ->
            Error (Insufficient_stock item.sku)
        | item :: rest -> count (n + item.quantity) rest
      in
      count 0 items
[@@description "Preview an order and check each line against sample stock."]
[@@scope "orders:read"]
