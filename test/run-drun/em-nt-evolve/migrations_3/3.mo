import Prim "mo:⛔";
import NativeTable "mo:native-table/NativeTable";
import T "../Types";

// Changes the row type of orders and few again: drops coupon, paid and placed, adds gift. Both
// tables got the same writes since the last change, so both changes pack the same rows. A change
// that drops a field also queues every row group for a rewrite without it, and orders holds 9 row
// groups more than few, so its change costs less than 600 instructions a row group more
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
    Prim.debugPrint("evolve cost per row group: " # debug_show (a > b and a - b < 9 * 600));
    { orders; few }
  }
}
