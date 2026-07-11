# Nominal, Connection-Bound Repositories

**Implementation status (2026-07-11): complete.** The connectionless effect,
production handler factory, test handlers, demo, guide, and sesh-importer migration
are implemented. Base and nominal repository tests pass, two nominal repositories
retain distinct backends when installed together, and the live PostgreSQL demo
passes reads, relation preloads, joins, writes, and transactions.

## Summary

Refactor Kraken's execution API so a repository handler owns its PostgreSQL
connection. Application and domain functions no longer thread `Connection` values
or require a separate pool/context effect: they perform connectionless operations
through one repository effect.

`Db.Repo` is both the directly usable single-database effect and the template an
application may copy with Saga's existing `neweffect` declaration. Nominal copies
remain entirely separate effects: there is no source satisfaction, implicit
conversion, or generated handler adaptation.

This work changes Kraken and its application call sites. The required Saga support
for handler-valued parameters captured by handler factories and open-row evidence
forwarding has been fixed and verified separately. No new compiler semantics and
no saga_pgo changes are required.

## Design Decisions

- A production repository handler captures exactly one `Connection`.
- Kraken's public execution functions no longer take `Connection`.
- `Db.Repo` contains the complete execution surface so a `neweffect` copy is
  independently usable without falling back to ordinary functions that require
  the source effect.
- A single-database application may use `Db.Repo` directly.
- An application that wants semantic or multiple repository identities declares
  `neweffect AuthRepo = Db.Repo`, `neweffect DataRepo = Db.Repo`, and so on.
- Applications define a handler specifically for each nominal effect. The handler
  delegates to an explicit `Handler Db.Repo`; this is application code, not an
  implicit relationship between the effects.
- The transaction callback uses an open effect row. It does not name `Db.Repo`, so
  copying the effect requires no compiler-side self-reference rebasing.
- Concrete handlers are installed at application composition boundaries, never
  inside leaf query functions.
- A route requiring two databases declares both nominal effects. This is explicit
  because no transaction can atomically span the two repositories.

## Compiler Validation

The exact nominal adapter and open-row transaction shape has been validated against
the current compiler with `saga check`, `saga build`, and `saga run`:

- A `Handler Db.Repo` parameter can be captured by a function returning
  `Handler AuthRepo` and used directly in its handler arms.
- An open-row transaction callback can be forwarded through the base handler and
  invoked under a nominal transaction-body handler without losing effect evidence.
- `AuthRepo` remains nominal and does not satisfy or substitute for `Db.Repo`.

Do not use a recursively self-constructing adapter (`auth_repo backend` installed
inside its own transaction arm). Use a separate transaction-body handler, matching
Kraken's current non-recursive production design and explicit nested-transaction
rejection.

## Target Kraken API

```saga
pub effect Repo {
  fun run : Prepared a -> Result (Returned Dynamic) QueryError
  fun all : Prepared a -> Result (List a) DbError
  fun one : Prepared a -> Result (Maybe a) DbError
  fun exactly_one : Prepared a -> Result a DbError
  fun exec : Prepared Unit -> Result Int DbError
  fun transaction :
    (Unit -> Result a e needs {Rollback e, ..r})
    -> Result a (TransactionError e)
    needs {..r}
}

pub fun postgres_repo : Connection -> Handler Repo
pub handler empty_repo for Repo
pub fun rejecting_repo : String -> Handler Repo
```

Keep connectionless ordinary wrappers for applications using the base effect:

```saga
pub fun run : Prepared a -> Result (Returned Dynamic) QueryError needs {Repo}
pub fun all : Prepared a -> Result (List a) DbError needs {Repo}
pub fun one : Prepared a -> Result (Maybe a) DbError needs {Repo}
pub fun exactly_one : Prepared a -> Result a DbError needs {Repo}
pub fun exec : Prepared Unit -> Result Int DbError needs {Repo}
pub fun transaction :
  (Unit -> Result a e needs {Repo, Rollback e, ..r})
  -> Result a (TransactionError e)
  needs {Repo, ..r}
```

The wrappers simply invoke the corresponding `Repo` operation. Nominal effects do
not use these wrappers; they invoke their copied operations through their own
namespace (`AuthRepo.one!`, `DataRepo.exec!`, etc.).

## Application Shapes

### Single Database

```saga
fun load_user : Int -> Result (Maybe User) Db.DbError needs {Db.Repo}
load_user id = Db.one (user_query id)

main () = {
  let connection = connect config
  let repo = Db.postgres_repo connection
  app () with repo
}
```

### Nominal Repositories

```saga
pub neweffect AuthRepo = Db.Repo
pub neweffect DataRepo = Db.Repo
```

Each application-owned adapter is explicit and exact. It does not make the nominal
effect satisfy `Db.Repo`:

```saga
fun auth_transaction_body : Handler Db.Repo -> Handler AuthRepo
auth_transaction_body backend = handler for AuthRepo {
  run query = resume (Db.run query with backend)
  all query = resume (Db.all query with backend)
  one query = resume (Db.one query with backend)
  exactly_one query = resume (Db.exactly_one query with backend)
  exec statement = resume (Db.exec statement with backend)
  transaction _body = resume Err (Db.TransactionFailed Db.NestedTransaction)
}

fun auth_repo : Handler Db.Repo -> Handler AuthRepo
auth_repo backend = handler for AuthRepo {
  run query = resume (Db.run query with backend)
  all query = resume (Db.all query with backend)
  one query = resume (Db.one query with backend)
  exactly_one query = resume (Db.exactly_one query with backend)
  exec statement = resume (Db.exec statement with backend)
  transaction body = {
    let body_handler = auth_transaction_body backend
    resume (Db.transaction (fun () -> body () with body_handler) with backend)
  }
}
```

`data_repo` has the same shape but returns `Handler DataRepo`. This small amount of
deliberate application code is the nominal boundary and can later hold
repository-specific logging, metrics, or policy.

Domain functions and routes then expose exact dependencies:

```saga
fun find_user : Int -> Result (Maybe User) Db.DbError needs {AuthRepo}
find_user id = AuthRepo.one! (user_query id)

fun load_activity : Int -> Result (List Activity) Db.DbError needs {DataRepo}
load_activity id = DataRepo.all! (activity_query id)

fun dashboard : Int -> Response needs {AuthRepo, DataRepo}
dashboard id = {
  let user = find_user id
  let activity = load_activity id
  render_dashboard user activity
}
```

Production wiring creates each base backend and adapts it explicitly:

```saga
let auth = auth_repo (Db.postgres_repo auth_connection)
let data = data_repo (Db.postgres_repo data_connection)

dashboard id with {auth, data}
```

## Kraken Implementation

### Connectionless Execution

- Replace the current low-level `Repo.execute Connection Prepared` operation with
  the complete operation set above.
- Move existing connection-explicit implementations behind private `*_on`
  functions. They retain the current SQL execution, decoding, relation preload,
  no-op statement, and affected-row behavior.
- `postgres_repo connection` returns a dynamic handler whose arms call the private
  implementations with the captured connection.
- The production transaction arm reinstalls a transaction-body repository handler
  around the callback, as today, and delegates lifecycle management to saga_pgo.
- Keep the current explicit nested-transaction rejection and
  `TransactionFailed NestedTransaction` behavior.

### Module Ownership

- `Kraken.Query` owns `Repo`, read execution, handler factories, and transactions.
- `Kraken.Write.exec` becomes the connectionless wrapper over `Repo.exec`; move only
  the minimal private affected-row implementation needed by the production handler
  to a non-circular owner.
- `Kraken.Db` continues re-exporting the complete public surface.
- Do not expose the private connection-explicit implementation functions as a
  second public API.

### Empty Repository

`empty_repo` is a type-safe, deterministic unit-test handler:

```text
run          -> Ok Returned { count: 0, rows: [] }
all          -> Ok []
one          -> Ok Nothing
exactly_one  -> Err (ExpectedOneRow 0)
exec         -> Ok 0
transaction  -> run the callback under empty_repo;
                Ok commits logically, Err/rollback! returns RolledBack
```

It never opens a connection and never interprets SQL.

### Rejecting Repository

`rejecting_repo message` fails immediately when `run`, `all`, `one`,
`exactly_one`, or `exec` is performed. Use a panic/test failure rather than
inventing a database error constructor.

Its `transaction` arm still runs the callback under the same rejecting handler.
This allows tests to prove validation or authorization exits before the first
actual database operation, even when application code wraps the path in a
transaction.

## Testing Strategy

### Kraken Tests

- Every base wrapper invokes its matching `Repo` operation.
- `postgres_repo` captures its connection; two handler values execute against two
  different pools when scoped separately.
- Reads, writes, relation preloads, successful transactions, returned `Err`, and
  `rollback!` preserve current behavior after connection removal.
- Nested transactions remain deterministically rejected.
- `empty_repo` implements every result listed above, including transaction error
  mapping and non-resuming `rollback!`.
- `rejecting_repo` permits a transaction callback that performs no DB operation
  and fails as soon as one is attempted.

### Application Tests

- Query rendering tests inspect `Prepared.sql` and `Prepared.params` without a
  handler.
- Logic that does not require returned rows uses a nominal adapter over
  `Db.empty_repo` or `Db.rejecting_repo`.
- Tests requiring realistic non-empty decoded rows use
  `Db.postgres_repo test_connection` through the same nominal adapter used in
  production.
- Rich business-logic mocking belongs above Kraken in a domain-specific effect
  with concrete operations and result types; Kraken will not implement an
  in-memory SQL engine or unsafe arbitrary typed response queue in this work.

Example nominal test wiring:

```saga
dashboard id with {
  auth_repo Db.empty_repo,
  data_repo (Db.postgres_repo test_data_connection),
}
```

## Migration

- Update Kraken's demo from `Db.all connection prepared` to `Db.all prepared` and
  bind `let repo = Db.postgres_repo connection` once at the root.
- Update transactions from `Db.transaction connection body` to
  `Db.transaction body`.
- Migrate sesh-importer to create its connection at composition time and install
  the captured handler; remove its `DbCtx` connection effect entirely.
- Update the guide and generated reference docs with both the direct single-repo
  pattern and the nominal multi-repo pattern.
- Document that concrete handlers belong at composition boundaries so leaf
  functions remain replaceable in tests.
- This is a breaking pre-release API change; do not preserve connection-explicit
  compatibility aliases.

## Acceptance Criteria

- A single-database application has no pool effect and no connection arguments in
  database functions; its service signatures mention only `{Db.Repo}`.
- A multi-database route can declare `{AuthRepo, DataRepo}` and execute both with
  independently captured PostgreSQL connections.
- Replacing either nominal handler with an empty, rejecting, or test-PostgreSQL
  backend requires no application-code change.
- Kraken, its live PostgreSQL demo, and sesh-importer typecheck and build.
- Existing read/write/preload/transaction runtime behavior remains unchanged.

## Explicit Non-Goals And Follow-Up

- No source-effect satisfaction or implicit relation between a `neweffect` and
  `Db.Repo`.
- No compiler-generated handler adapter, effect inheritance, new effect conversion
  rule, or additional Saga compiler work.
- No cross-database transaction abstraction.
- No in-memory PostgreSQL implementation.
- An Ecto-style transaction sandbox remains the next testing work order. A useful
  sandbox must define savepoint behavior for application transactions inside the
  outer test transaction and process ownership for spawned workers; do not ship a
  misleading partial sandbox as part of this refactor.
