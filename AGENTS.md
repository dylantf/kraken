# AGENTS.md

Kraken is a typed, composable PostgreSQL query builder written in **Saga** (a
statically-typed functional language compiling to Core Erlang / BEAM). Full type
inference of result-row shapes, including nullability from join kind. Not an ORM;
raw SQL is an escape hatch at every layer.

Saga lives outside this repo (compiler at `~/.saga/bin/saga` on PATH,
`github:dylantf/saga`).

## Commands

Run `saga` from the repo root:

- `saga check` — typecheck without building. **The fast inner loop; use it to
  validate changes.**
- `saga test [FILTER]` — run tests.
- `saga build` / `saga run` — compile / run the demo (`saga run` needs a live
  Postgres `kraken_testing`, user/pass `postgres`, port 5432).
- `saga emit` — dump generated Core Erlang (for debugging codegen / FFI).
- `saga fmt <FILE>` — format a file.

## Layout

Five source files:

- `lib/Core.saga` (`Kraken.Core`) — the vocabulary: `PgType`, `Col`/`Table`/
  `Nullable`/`Array`/`Jsonb`, the typed-SQL layer (`Sql a` = fragment + decoder,
  `Expr`, `SqlFrag`, `Projection`), the `build Selection` record-builder, and all
  predicate / aggregate / cast / window helpers.
- `lib/Query.saga` (`Kraken.Query`) — the `QueryBuild` effect DSL (`from!`/`join!`/
  `where_!`), `select`, SQL rendering, `Prepared`, the `Repo` effect + `pg_repo`,
  execution (`all`/`one`/`exactly_one`), preloads/relations, transactions.
- `lib/Write.saga` (`Kraken.Write`) — DML: insert / update / delete / upsert and
  their `*_returning` variants.
- `lib/Db.saga` (`Kraken.Db`) — re-export barrel; app code imports this as `Db`.
- `lib/kraken_unsafe.erl` — tiny Erlang FFI (`from_dynamic`, `slice_all_null`).

`src/Read.saga` is the canonical schema example: domain record + column record +
`impl ColumnSet` + `Db.table`, all hand-written (no derives). The `docs/guide/`
pages describe the library surface; `dev/planning/` holds the roadmap.

## Nullability model

Nullability comes from exactly two places: the schema and the join kind. Columns
are uniform `Db.Col a` (a schema-nullable column is `Db.Col (Maybe a)`); `from!` /
`inner_join!` give plain columns, `left_join!` gives a `Db.Nullable` scope that
selects as `Maybe row` (via the `slice_all_null` sentinel). To reference a
left-joined column in a predicate/order use `Db.unwrap_cols` — **never in
`select`** (it drops the `Maybe` and fails at decode time).

## Saga language

- **No significant whitespace + automatic semicolons** — a function application
  split across lines leaves the function unapplied. Keep application on one line,
  or use `let` / piping.
- **`with {…}` handler order**: a dependent handler comes first. `pg_transaction
needs {Postgres}`, so wire `with {pg_transaction, pg, console}`.
- The Erlang FFI uses `@external("erlang", mod, fun)`; pgo represents SQL `NULL`
  as the atom `null`.
