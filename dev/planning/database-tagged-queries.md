# Database-Tagged Queries And Repositories

## Status

Future extension. Do not implement as part of the nominal repository refactor.

## Motivation

Nominal repositories distinguish application capabilities such as `AuthRepo` and
`DataRepo`, but Kraken's current query values do not carry a database identity:

```saga
Db.Prepared User
Db.Table Users
```

Because a copied repository retains the same operation signatures, this currently
typechecks even when the query was built from tables belonging to another logical
database:

```saga
AuthRepo.one! data_sesh_query
```

The repository handler controls where the query executes, but the type system does
not prove that its tables belong there.

## Proposed Direction

Thread a phantom logical-database tag through tables, query construction, prepared
queries, and repositories:

```saga
type AuthDb = AuthDb
type DataDb = DataDb

Db.Table AuthDb Users
Db.Table DataDb Seshes

Db.Prepared AuthDb User
Db.Prepared DataDb Sesh
```

The repository interface becomes parameterized by the same tag:

```saga
effect Repo db {
  fun run : Prepared db a -> Result (Returned Dynamic) QueryError
  fun all : Prepared db a -> Result (List a) DbError
  fun one : Prepared db a -> Result (Maybe a) DbError
  fun exactly_one : Prepared db a -> Result a DbError
  fun exec : Prepared db Unit -> Result Int DbError
  fun transaction :
    (Unit -> Result a e needs {Rollback e, ..r})
    -> Result a (TransactionError e)
    needs {..r}
}

Applications can then mint repository capabilities tied to their logical database:

```saga
neweffect AuthRepo = Db.Repo AuthDb
neweffect DataRepo = Db.Repo DataDb
```

Expected behavior:

```saga
AuthRepo.one! auth_user_query  # works
DataRepo.one! data_sesh_query  # works
AuthRepo.one! data_sesh_query  # type error
```

## Query Construction

The database tag must also constrain every table participating in one SQL query:

```saga
effect QueryBuild db {
  fun from : Table db cols -> cols
  fun inner_join : Table db cols -> (cols -> Expr) -> cols
  fun left_join : Table db cols -> (cols -> Expr) -> Nullable cols
  # ...
}

fun query :
  (Unit -> Select row needs {QueryBuild db})
  -> Prepared db row
```

The first table normally pins `db`; subsequent joins, CTEs, derived tables, and
relations must use the same tag. This makes an accidental cross-database join fail
before SQL rendering:

```saga
let u = from! users       # QueryBuild AuthDb
let s = inner_join! seshes ... # expects AuthDb, receives DataDb
```

Raw statements with no table to infer from will need an explicit database witness
or typed constructor, for example:

```saga
Db.raw_query (Db.database : Db.Database AuthDb) "SELECT ..."
```

The exact witness API remains open.

## Logical Database Versus Physical Pool

The tag represents a logical database/schema contract, not a connection pool.
Several physical pools may safely share one tag:

```saga
Db.postgres_repo primary_connection : Handler (Db.Repo DataDb)
Db.postgres_repo replica_connection : Handler (Db.Repo DataDb)
```

That allows one `Prepared DataDb row` to execute against a primary, replica, test
database, or transaction-scoped backend. Pool selection remains runtime wiring;
schema compatibility remains compile-time evidence.

Two PostgreSQL schemas that are intentionally queryable through one connection can
share a tag. Separate tags should mean that Kraken refuses to combine or execute
their tables together.

## Required Refactor Surface

The tag would need to propagate through at least:

- `Table`
- `Prepared`
- `Repo`
- `QueryBuild`
- joins and full-join helpers
- derived tables and CTEs
- relation and preload definitions
- insert, update, delete, upsert, and returning queries
- raw SQL entry points
- production/test repository handlers

Inference should hide the tag in ordinary query bodies, but exported signatures and
schema declarations will expose it. The design should be spiked against real Kraken
schemas before committing to the migration.

## Open Questions

- Can `ColumnSet` or a small functional trait infer the database tag from a column
  record, reducing annotations on `Table` declarations?
- Should the public name be `Database`, `DatabaseTag`, or `Schema`? `Database` is
  less likely to be confused with PostgreSQL's own schema namespace.
- What is the least noisy explicit witness for table-free raw SQL?
- Should migrations carry the same tag, if Kraken eventually gains a migration
  layer?
- How should PostgreSQL foreign tables or deliberate cross-database facilities opt
  into a shared tag?

## Non-Goals

- The tag does not provide distributed transactions.
- It does not inspect a live database or prove migrations were applied.
- It does not distinguish primary from replica; both may implement the same logical
  database contract.
- It does not imply that a nominal effect satisfies its source effect.
