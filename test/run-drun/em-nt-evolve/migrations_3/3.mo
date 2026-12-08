import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";
import T "../Types";

// Changes the row type of orders and few again: drops coupon, paid and placed, adds gift. Both
// tables got the same writes since the last change, so both changes pack the same rows. A change
// that drops a field also queues every row group for a rewrite without it, so the change of orders,
// which holds 9 row groups more than few, costs more; but it reads no row, so it costs less than
// two instructions more for each of the 39,000 rows orders holds more than few
module {
  public func migration(old : { orders : T.Orders<T.OrderV2>; few : T.Orders<T.OrderV2>; stale : T.Orders<T.OrderV1> }) : {
    orders : T.Orders<T.OrderV3>;
    few : T.Orders<T.OrderV3>
  } {
    let start = Prim.performanceCounter(0);
    let orders : T.Orders<T.OrderV3> = old.orders.evolve();
    let middle = Prim.performanceCounter(0);
    let few : T.Orders<T.OrderV3> = old.few.evolve();
    let end = Prim.performanceCounter(0);
    let (a, b) = (middle - start, end - middle);
    Prim.debugPrint("evolve reads no row: " # debug_show (a > b and a - b < 2 * 39_000));
    { orders; few }
  }
}
