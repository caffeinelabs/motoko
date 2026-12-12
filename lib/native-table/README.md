# NativeTable

A `NativeTable<K, R>` maps keys of type `K` to rows of type `R`. Its rows live in the table's own
pages, outside the garbage-collected heap, and survive upgrades with the actor.

- `K`: a scalar (`Nat`, `Int`, `Nat8`–`Nat64`, `Int8`–`Int64`, `Float`, `Bool`, `Char`, `Text`,
  `Blob` or `Principal`), or a tuple of 2 to 7 of them: `NativeTable<(Text, Nat), Item>`.
- `R`: a scalar, or a record of immutable fields, each a scalar, an immutable array, or an option of
  either. An array's elements are scalars, options of scalars, or records whose fields are those
  (see Arrays in rows).

The library is not part of the compiler's releases: it comes from a checkout of the Motoko
repository, in the folder `lib/native-table`. Give that folder to the compiler as the package
`native-table`, with `moc --package native-table <path to lib/native-table>`, and import it:

```motoko no-repl
import NativeTable "mo:native-table/NativeTable"
```

- Native tables need the native compiler, `moc`. `moc.js` rejects a program that uses them with
  error M0280.
- Tables run in compiled code only. The interpreter, `moc -r`, traps on a table call with
  `native tables need compiled code`.
- At the end of every install and upgrade, a table no actor field, stable or transient, holds is
  freed: its memory goes back for the other tables, and when no field holds a table, all table
  memory goes back to the heap. A table a migration builds and puts in no field is freed then too.
  There is no call that drops a table: a `var` field given another table keeps the old one until
  the next upgrade, and a table that two fields hold stays while either holds it.
- Tables live in their own part of Wasm memory, taken in steps of 64 MiB: the first table takes
  64 MiB at once, and the tables grow by 64 MiB whenever they fill what they have. A step that no
  longer holds any table data goes back at once, for the program's other objects.
- When tables have filled memory up to the canister's Wasm memory limit, a write that needs a new
  step traps and is rolled back, and so does an upgrade whose migration needs one, as `evolve` and
  building a table do; removing a few rows may free no step. Nothing is lost: raising the
  canister's `wasm_memory_limit` lets writes and upgrades run again. An upgrade's migrations and
  its `preupgrade` and `postupgrade` functions can use the 256 MiB the runtime keeps in reserve for
  upgrades; the collector keeps the rest.
- The garbage collector decides when to run by the program's other objects: adding rows starts no
  collection, and large tables do not put off collecting other garbage or make it more frequent.
  Table memory counts only toward whether memory is more than 80% full, where collections run
  far more often.
- Tables survive upgrades that keep main memory. An upgrade by graph copy traps while a table exists,
  that is, while a field holds one (see Traps).
- A stable table's key type cannot change in an upgrade. Its row type changes through `evolve` in the
  upgrade's migration function (see Change the row type at upgrade).

## Create

A table is built in the initializer of a stable actor field, which runs once, when the field first
appears, or in an enhanced-migration function, which runs once, at the upgrade that brings it (see
Change the row type at upgrade). Anywhere else, `build` does not compile (error M0281): in a method,
a function, a transient field, a class body, a module, or the `(with migration = …)` function of an
actor, which runs at every upgrade. A `do` block or a record literal inside a stable field's
initializer can build tables too.

Indexes are declared when the table is built and cannot be added later.

```motoko no-repl
type Order = { customer : Text; city : Text; amount : Nat; paid : Bool; placed : Int; note : ?Text };

let orders = NativeTable.empty<Nat, Order>()
  .createIndex(["city"])
  .createIndex(["amount"])
  .createIndex(["city", "placed"]) // several fields: ordered by city, then by placed
  .build();

let plain = NativeTable.empty<Text, Nat>().build() // no indexes
```

A key of several fields is a tuple:

```motoko no-repl
type Item = { name : Text; qty : Nat };

let items = NativeTable.empty<(Text, Nat), Item>().build();
items.add(("doc-7", 3), { name = "pen"; qty = 2 });
let i = items.get(("doc-7", 3))
```

- An index has 1 to 7 fields; a table has at most 63 indexes.
- Declaring the same field list twice gives one index.
- `.createUniqueIndex(["email"])` declares an index that holds each value for one row at most. A
  value with null in one of its fields is never refused. Declared both ways, an index is unique.
- `.withoutNullRows()` makes `update` and `upsert` remove the row they leave with every field null,
  and an `upsert` of nulls only to a key with no row insert nothing and give false. A row with a
  field that is not an option is never removed. `clear` and `evolve` keep this.
- Every index holds every row from the start, and every write keeps it current.
- An actor field, stable or transient, holds a table only as the field's own type: a table, a view
  of one, or a record that adds fields to them. A field whose type holds a table inside an array,
  option, tuple, record, variant or other value does not compile (error M0282), nor does such a
  parameter of an included mixin. Values inside a method can hold tables in any form, such as an
  array of tables.
- A key that is a tuple is written and read whole: scans and walks give it as the tuple. To find
  the rows of one part of it, index a field that holds that part.

## Write

| Call | Does |
|---|---|
| `t.add(k, r)` | inserts `r` under `k`, or replaces the row `k` has |
| `t.insert(k, r) : Bool` | as `add`; true when `k` was new |
| `t.tryAdd(k, r) : Bool` | as `add`; false, writing nothing, when a unique index has the value of `r` for another row |
| `t.update(k, fields) : Bool` | sets the fields of the record `fields` in the row `k` has; true when `k` had a row; when not, writes nothing and gives false |
| `t.upsert(k, fields) : Bool` | as `update` when `k` has a row; when not, inserts one from `fields`, with null in the row's other fields; true when `k` was new |
| `t.append(k, fields) : Bool` | adds the elements of each array of the record `fields` at the end of that array field of the row `k` has (see Arrays in rows); true when `k` had a row; when not, writes nothing and gives false |
| `t.remove(k)` | removes the row `k` has, if any |
| `t.delete(k) : Bool` | as `remove`; true when `k` had a row |
| `t.clear()` | removes every row, with its index entries, at a cost that does not grow with the table: `size` is 0, and sums, counts, `min` and `max` start again from no rows; the indexes stay declared |

Change one field:

```motoko no-repl
ignore orders.update(7, { paid = true })
```

- `fields` has some of the fields of `R`. Only those fields are written: the indexes on them move,
  and their totals change by the difference.
- A field of `fields` has the type of the row's field, or a `Nat` for an `Int` field (`?Nat` for
  `?Int`), so `{ placed = 0 }` needs no annotation. Write `null` with its type:
  `{ note = null : ?Text }`.
- `update` traps when `fields` has a field `R` lacks, or a field of another type.
- `upsert` compiles only when `fields` is a record, each field of `R` it leaves out is an option,
  and `R` has each of its fields, of its type.

## Read by key

| Call | Gives |
|---|---|
| `t.get(k) : ?R` | the row `k` has, or null |
| `t.containsKey(k) : Bool` | whether `k` has a row |
| `t.size() : Nat`, `t.isEmpty() : Bool` | the number of rows |

## Read some fields

A view reads the rows of a table with only some of their fields. Its row type `P` has some of the
fields of `R`, each with the same name and type, and a read of the view reads only those fields.

```motoko no-repl
type Name = { customer : Text; city : Text };

let names : NativeTable.NativeTable<Nat, Name> = orders.view();

let n = names.get(7); // ?{ customer; city }: only these two fields are read

for (id, o) in names.indexEntries(["amount"], ?[#nat(100)], null) { /* … */ }
```

- A view is a `NativeTable<K, P>` over the same rows and indexes. Every read works on it. Field
  names in index field lists, filters and totals can be any field of the table, and `fieldTypes`
  lists the table's fields.
- `view` takes `P` from the declared type, as `evolve` does; or give all three types:
  `orders.view<Nat, Order, Name>()`.
- When `P` has a field `R` lacks, or a field of another type, `view` does not compile (M0279).
- A view of no field, `NativeTable<K, {}>`, reads only the keys: its index walks and scans read
  no field of the row, and `entriesWhere` only the filtered field. `keys()` reads only the keys,
  on a table too.
- `remove` and `delete` on a view remove the whole row; `add`, `insert`, `tryAdd`, `update`, `upsert`,
  `append` and `evolve` on a view trap.
- After `evolve`, make views from the table `evolve` returns.

## Arrays in rows

A field can hold an array, whose elements are scalars, options of scalars, or records of fields of
those, or an option of such an array:

```motoko no-repl
type Person = {
  name : Text;
  codes : [Text];
  scores : [?Nat];
  tags : ?[Text];
  history : [{ amount : Nat; since : Int; note : ?Text }]
};

let people = NativeTable.empty<Nat, Person>().createIndex(["name"]).build();

people.add(1, {
  name = "Ada";
  codes = ["CH", "DE"];
  scores = [?3, null];
  tags = null;
  history = [{ amount = 100; since = 0; note = null }]
});

ignore people.update(1, { codes = ["CH", "DE", "FR"] })
```

- An array field is read and written whole, by every read and write, `update` and views included.
- `append` adds elements at the end of array fields without the caller reading them:
  `ignore people.append(1, { codes = ["IT"] })`. A null array in the row counts as empty; a null in
  `fields` adds nothing.
- An array field cannot be in an index, a filter or a total: those calls trap with
  `a field of an array type has no index, filter or total`.
- `evolve` adds an array field as it adds any field, as an option: `tags : ?[Text]`.
- `update` takes a `Nat` for an `Int` field, but not a `[Nat]` for an `[Int]` field: write such an
  array with its type, `[1, 2] : [Int]`.
- Any other array, a mutable one included, is not a row field: such a table does not compile
  (error M0279).

## Scan

| Call | Gives |
|---|---|
| `t.entries()` | every `(K, R)` |
| `t.keys()`, `t.values()` | every key, every row |
| `t.reverseEntries()` | every `(K, R)`, newest first |

Each scan has a variant that gives its first `count` rows at most and reads no more:
`t.firstEntries(count)`, `t.firstKeys(count)`, `t.firstValues(count)`,
`t.firstReverseEntries(count)` and `t.firstEntriesWhere(field, filter, count)`.

Scans go in the table's own order: the order the keys were first added, not key order. `add` over
a key the table has, `update` and `upsert` keep a row's place; a key removed and added again comes
last; after `clear` the order starts again. A row that stays in the table while a scan runs comes
exactly once, even when other rows are added or removed in between. For key order, walk an index.

## Read through an index

An index is named by its field list, as declared. A key has one cell per field of the index, in
its order:

| Cell | For fields of type |
|---|---|
| `#nat(n)` | `Nat`, `Nat8`–`Nat64`, `Char` |
| `#int(i)` | `Int`, `Int8`–`Int64` |
| `#float(f)`, `#bool(b)`, `#text(t)`, `#blob(b)`, `#principal(p)` | the same type |
| `#null_` | an option field that is null |

| Call | Gives |
|---|---|
| `t.count(index, key) : Nat` | the number of rows with that key |
| `t.indexEntries(index, from, to)` | the `(K, R)` from key `from` to key `to`, both included, smallest first; `null` for an open end |
| `t.reverseIndexEntries(index, from, to)` | the same, largest first: from `from` down to `to` |
| `t.indexEntriesAt(index, from, to, offset)` | `indexEntries` from its `offset`-th row on, 0 the first |
| `t.reverseIndexEntriesAt(index, from, to, offset)` | `reverseIndexEntries` from its `offset`-th row on |
| `t.removeIndexRange(index, from, to) : Nat` | removes the rows `indexEntries(index, from, to)` gives, in one call; how many |
| `t.minEntry(index) : ?(K, R)` | the row with the smallest key whose first field is not null |
| `t.maxEntry(index) : ?(K, R)` | the row with the largest such key |
| `t.groupCounts(index)` | each distinct key with its number of rows, as `([Cell], Nat)`, smallest key first |

```motoko no-repl
let zurich = orders.count(["city"], [#text("Zurich")]);

for (id, o) in orders.indexEntries(["amount"], ?[#nat(100)], ?[#nat(500)]) { /* … */ };

let biggest = orders.maxEntry(["amount"]);

for (key, n) in orders.groupCounts(["city"]) { /* … */ }; // ([#text("Basel")], 12), ([#text("Bern")], 7), …

// Zurich orders from the last 7 days, newest first
for (id, o) in orders.reverseIndexEntries(["city", "placed"], ?[#text("Zurich"), #int(now)], ?[#text("Zurich"), #int(now - week)]) { /* … */ }
```

- `count` takes a cell for every field of the index, or for its first fields only:
  `orders.count(["city", "placed"], [#text("Zurich")])` counts every Zurich order. Either way it
  costs about the same however many rows it counts.
- Rows whose indexed field is null are in the index; null comes before every value.
- Rows with equal keys come in the table's own order.
- A walk fetches 64 rows per call to the table, `groupCounts` 64 keys.
- `indexEntriesAt` and `reverseIndexEntriesAt` do not read the rows before `offset`, so a page
  costs about the same at any offset: `orders.indexEntriesAt(["amount"], null, null, 64 * page)`.
- `removeIndexRange` costs less than removing the walk's rows one by one.
- Each walk has a variant that gives its first `count` rows at most and reads no more, the
  count last: `firstIndexEntries`, `firstReverseIndexEntries`, `firstIndexEntriesAt` and
  `firstReverseIndexEntriesAt`. A page: `orders.firstIndexEntriesAt(["amount"], null, null, 50 * page, 50)`.

## Filters

A filter asks something of the value of one field, of any type, with an index or without:

```motoko no-repl
type Bound = { #incl : Cell; #excl : Cell };
type Filter = { #eq : Cell; #range : { low : ?Bound; high : ?Bound } }
```

- `#eq(cell)`: the value equals the cell. `#eq(#null_)` asks for null on an option field.
- `#range { low; high }`: the value lies within both ends, each included (`#incl`), excluded
  (`#excl`) or open (`null`). A null value lies in no range.
- A cell is of the field's kind, as in an index key.

| Call | Gives |
|---|---|
| `t.entriesWhere(field, filter)` | the `(K, R)` whose field meets the filter, in the table's own order |
| `t.countWhere(field, filter) : Nat` | their number |
| `t.sumWhere(sumField, field, filter) : ?(Int, Nat)` | the sum and the number of the non-null values of `sumField` over those rows, `(0, 0)` when there are none; null when `sumField` is not of an integer type |

```motoko no-repl
let unpaid = orders.countWhere("paid", #eq(#bool(false)));

for (id, o) in orders.entriesWhere("placed", #range { low = ?#incl(#int(now - week)); high = null }) { /* … */ };

let zurich = orders.sumWhere("amount", "city", #eq(#text("Zurich"))) // ?(sum, rows with an amount)
```

- Each reads the table's rows. On an integer field, a row group whose smallest and largest value
  the filter rules out is skipped, and one whose values all meet it is counted without reading
  its rows.
- `entriesWhere` fetches 64 matching rows per call to the table. As in a scan, a row that stays in
  the table while it runs comes exactly once.

## Totals

Integer fields only: `Nat`, `Int`, `Nat8`–`Nat64`, `Int8`–`Int64`, and options of them, with an
index or without. The table keeps the totals current on every write, so `sum`, `sumCount` and
`avg` are one read at any table size. It also keeps each row group's smallest and largest value,
so `min` and `max` read one value per group of 4,096 rows.

| Call | Gives |
|---|---|
| `t.sum(field) : ?Int` | the sum of the non-null values; 0 when there are none |
| `t.sumCount(field) : ?(Int, Nat)` | the sum and the number of non-null values |
| `t.avg(field) : ?Float` | their average; null when there are none |
| `t.min(field) : ?Int` | the smallest non-null value; null when there is none |
| `t.max(field) : ?Int` | the largest non-null value; null when there is none |

Each is null for a field of any other type, and traps for an array field. After a removal or a
replacement takes away a group's smallest or largest value, `min` or `max` reads that group's rows
until a write brings the group an exact one again.

## Other

| Call | Does |
|---|---|
| `t.fieldTypes() : [(Text, FieldType)]` | the row's fields and their types: `{ scalar; optional; array }` |
| `t.maintain(budget) : Bool` | runs whole steps of the table's upkeep until about `budget` instructions are used; true while work is pending |

A `FieldType` gives the field's scalar type and whether the field is an option. `array` is null for
a field that is not an array. For an array field it is `?{ optional }`, whether the elements are
options, and `scalar` is the elements' scalar type. A field of an array of records is listed once
per field of the record, as `"history.amount"`, with that field's scalar type, and
`array.optional` says whether that field is an option.

A step of upkeep rewrites one group of up to 4,096 rows without its removed rows once removals have
taken half the rows it held (and before 1,024 removed rows build up), or without the values of a
field `evolve` dropped, unless that would give back no memory, or once replacements have left it with
many changed fields; drops a group with no row left; gives back part of the memory of the rows
`clear()` removed; or gives back pages that removed rows left empty, which it looks for once removals
have freed about a sixteenth of the table's memory since it last looked; `maintain` can go past
`budget` by the step it started last. Each write already runs one step when work is pending. Call
`maintain`, from a timer for example, for a table that receives no writes. A table that removals
leave empty, once it has filled a group of rows since it was made or last cleared, is cleared as
`clear()` clears it, so that its upkeep gives back all but an empty table's memory.

The newest rows, up to 4,096 of them, are kept unpacked until a group of rows fills. Once removals
take every one of them, the write that removes the last frees the memory they took. Once they take
about 1 MiB, a write that grows one of them packs them into a group first, as the `add` that
fills a group does, so replacing them over and over does not take more memory.

## Change the row type at upgrade

With enhanced migration (`moc --enhanced-migration ./migrations`), the table is made by a migration,
and a later migration calls `evolve` on it. `evolve` returns the same table, with the same rows and
indexes, under the new row type.

The first migration makes the table. Orders have a `note`:

```motoko no-repl
// migrations/20261101_000000_Orders.mo
import NativeTable "mo:native-table/NativeTable";

module {
  type Order = { customer : Text; city : Text; amount : Nat; paid : Bool; placed : Int; note : ?Text };

  public func migration(_ : {}) : { orders : NativeTable.NativeTable<Nat, Order> } {
    { orders = NativeTable.empty<Nat, Order>().createIndex(["city"]).createIndex(["amount"]).build() }
  }
}
```

A later migration drops `note` and adds `coupon`:

```motoko no-repl
// migrations/20261110_000000_Coupon.mo
import NativeTable "mo:native-table/NativeTable";

module {
  type OldOrder = { customer : Text; city : Text; amount : Nat; paid : Bool; placed : Int; note : ?Text };
  type Order = { customer : Text; city : Text; amount : Nat; paid : Bool; placed : Int; coupon : ?Text };

  public func migration(old : { orders : NativeTable.NativeTable<Nat, OldOrder> })
    : { orders : NativeTable.NativeTable<Nat, Order> } {
      { orders = old.orders.evolve() } // drops note, adds coupon
    }
}
```

The actor declares the table without an initializer:

```motoko no-repl
// src/main.mo
import NativeTable "mo:native-table/NativeTable";

actor {
  type Order = { customer : Text; city : Text; amount : Nat; paid : Bool; placed : Int; coupon : ?Text };

  let orders : NativeTable.NativeTable<Nat, Order>;

  public query func order(id : Nat) : async ?Order {
    orders.get(id) // an order stored before the upgrade has coupon = null
  }
}
```

- `evolve` may add fields of an option type. Rows stored before read them as null.
- It may drop fields. An index on a dropped field goes with it; the other indexes stay as they are.
- The memory of an index that goes with a dropped field is free at once, for the table's rows and
  indexes. A dropped field's memory comes back in the upkeep of the writes after the upgrade, one
  group of up to 4,096 rows a write, or sooner through `maintain`; until the groups are done, each
  such write costs more than usual. A group where it would give back no memory keeps the field's
  values, for example a dropped `Bool`.
- `evolve` only adds and drops fields: it does not rename a field or change a field's type.
- It traps, changing nothing, when a field keeps its name but changes its type, when a new field is
  not an option, or when the row type is a scalar or becomes one. The key type cannot change.
- `evolve` takes the new row type from the migration's declared result type, as in the example:
  `let t = old.orders.evolve()` alone does not compile. To write the types out, give all three:
  `old.orders.evolve<Nat, OldOrder, Order>()`.
- Its cost grows with the table: it packs at most one group of 4,096 rows, and when it drops a
  field it marks every group of rows for that upkeep and frees the index that goes with the field.
- Indexes cannot be added at upgrade.
- After `evolve`, use only the table it returns.
- Without `evolve`, a change of the row type does not compile.
- Only the upgrade calls a migration's `migration` function, once, so the tables it builds are built
  once. No other call of it compiles, nor any other use of it, in its own file included (error
  M0283). A program can import a migration file by its path for its types and its other fields.

## Traps

Each message starts with `native table: `.

| Message | Raised by | When |
|---|---|---|
| `the row type has no field of that name` | `build`; `update`, `append`; `sum`, `sumCount`, `avg`, `min`, `max`, `entriesWhere`, `countWhere`, `sumWhere` | a field name that the row lacks: in a field list given to `createIndex` or in `fields`, or given to the call |
| `a field has another type than the table's` | `update`, `append` | a field of `fields` that the row has with another type; `update` takes a `Nat` for an `Int` field and a `?Nat` for an `?Int` field |
| `append takes array fields only` | `append` | a field of `fields` that is not an array field |
| `a key that is a tuple is not one cell` | `NativeTableCells.cells` | `key` is true and the table's key is a tuple |
| `a field of an array type has no index, filter or total` | `build`; `entriesWhere`, `countWhere`, `sumWhere`; `sum`, `sumCount`, `avg`, `min`, `max` | an array field in a field list given to `createIndex`, or given to the call |
| `an index has 1 to 7 fields` | `build` | a field list given to `createIndex` that is empty or has more than 7 fields |
| `a table has at most 63 indexes` | `build` | a 64th distinct field list given to `createIndex` |
| `a canister makes at most 16,777,216 tables` | `build` | a table past the most a canister makes, which is at least 8,388,609 tables, counting every table it has made |
| `a unique index already has this value` | `add`, `insert`, `update`, `upsert` | a write that would give a second row the value a unique index has for another row; it writes nothing |
| `no index on these fields` | `count`, `indexEntries`, `reverseIndexEntries`, `indexEntriesAt`, `reverseIndexEntriesAt`, `removeIndexRange`, `minEntry`, `maxEntry`, `groupCounts` | a field list the table was not built with an index on |
| `index key does not match the index's fields` | the index reads; `entriesWhere`, `countWhere`, `sumWhere` | a key with the wrong number of cells, or a cell of the wrong kind; in a filter, a cell of the wrong kind, `#null_` for a field that is not an option, or `#null_` as a range end |
| `index key value out of range` | the index reads; `entriesWhere`, `countWhere`, `sumWhere` | a cell, of a key or a filter, outside its field's range, for example `#nat(300)` for a `Nat8` |
| `a field changes its type` | `evolve` | a field keeps its name but changes its type |
| `a new field is not an option` | `evolve` | a field the old row type lacks is not of an option type |
| `a row that is a scalar cannot change` | `evolve` | the old or the new row type is a scalar, and the two differ |
| `not a table of this key and row type` | every call on a table | a handle that does not name a table this program made with these key and row types, for example a record built by hand, a handle of a table an upgrade freed, or a table value or a view from before an `evolve` that changed the table's row type, unless a later `evolve` returned the table to that row type; and `add`, `insert`, `tryAdd`, `update`, `upsert`, `append` or `evolve` on a view |
| `graph-copy stabilization is not possible while a table exists` | `__motoko_stabilize_before_upgrade` | the start of an upgrade by graph copy, while a field holds a table |

## With OQL

A native table serves OQL queries through OQL's `NativeEntity` adapter, which needs OQL's support for
native tables; it is not part of this library, and the example below is not compiled here. The
table's key is a scalar, the row needs an `id` field with its own index, and the adapter reads the
table's indexes:

```motoko no-repl
let orders = NativeTable.empty<Nat, Order>().createIndex(["id"]).createIndex(["city"]).build();

include Expose({
  entities = [
    orders.entity("order", "Order", "id").edge("customer", "customer").public_().build(),
    customers.entityWith("customer", "Customer", "id").public_().build(),
  ]
})
```

One JSON query can then join native tables and OQL tables.
