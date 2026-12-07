---
title: Kraken.Query
---

## Types

### Prepared

```saga
record Prepared a {
  sql: String,
  params: List Value,
  decode: RelData -> Dynamic -> Result (a, List RelSlot) DecodeError,
  relations: List RelSpec,
  noop: Bool
}
```

A compiled query: rendered SQL, its bound parameters, and a decoder that turns
one result row into an `a`. Produced by `query` and consumed by `all`/`one`.

`noop` marks a statement that affects and returns no rows without a database
round trip — built for empty bulk operations (e.g. `Db.insert_all` on `[]`),
where there is no valid SQL to send. `all` short-circuits to `Ok []`, `exec` to
`Ok 0`; everything else carries `noop: False`.

### QueryLogMode

```saga
type QueryLogMode =
  | Errors
  | Queries
  deriving (Eq, Debug)
```

How much PostgreSQL execution logging a configured repository emits.
`Errors` emits only rejected statements; `Queries` emits every statement.
Parameter values are never included because they commonly contain secrets or
personally identifiable data.

### QueryKind

```saga
type QueryKind =
  | Run
  | All
  | One
  | ExactlyOne
  | Exec
  | Preload
  deriving (Eq, Show, Debug)
```

The repository operation responsible for executing a physical SQL statement.
Relation preloads are identified separately because one `all`/`one` call can
execute a parent statement followed by one or more preload statements.

### QueryLog

```saga
record QueryLog {
  kind: QueryKind,
  sql: String,
  param_count: Int,
  duration_us: Int,
  result: Result Int QueryError
}
```

A completed physical PostgreSQL statement. On success `result` contains the
row/affected count reported by PostgreSQL; on failure it contains the original
`QueryError`. SQL parameters remain redacted, but their count is available.

### RepoConfig

```saga
opaque type RepoConfig e
```

Configuration for a production repository. Start with `repo_config`, optionally
add a structured query sink with `log_queries`, then call `build_repo`.

### DbError

```saga
type DbError =
  | QueryFailed QueryError
  | DecodeFailed DecodeError
  | ExpectedOneRow Int
  deriving (Debug)
```

Why running a query failed: the database rejected it (`QueryFailed`) or a
returned row did not match the expected shape (`DecodeFailed`).

### Select

```saga
opaque type Select a
```

The result shape of a query builder: the value passed to `select` wrapped so a
builder closure's *return* is required to be a projection. `Select` is opaque, so
`select` is the only way to produce one — a query body therefore cannot forget to
select, return a bare record, or have an early selection silently shadowed.

### Relation

```saga
opaque type Relation pcols ccols child k
```

A to-many relation: a parent column matched to a child column. Build with
`has_many` or `has_many_through`, consume with `preload` → `List child` (or
`preload_where` to scope the loaded children). Accessors are *column* accessors
(over the parent's and child's column records), so keys are named exactly once
and the batched child query is generated for you.

authored_posts = Db.has_many posts posts_row (fun u -> u.id) (fun p -> p.author_id)

### RelationThrough

```saga
opaque type RelationThrough pcols jcols ccols child k link
```

A to-many relation through a join table. It consumes exactly like `Relation`
(`preload` → `List child`), but its type also records the join table columns and
the target-link key type.

### RelationOne

```saga
opaque type RelationOne pcols ccols child k
```

A to-one relation: the same join as `Relation`, built with `belongs_to` (the FK is
on the parent) or `has_one` (the FK is on the child, ≤1 per parent), and consumed
with `preload` → `Maybe child`. A distinct type so the to-one result shape follows
the relation automatically (and a to-many can't be mis-consumed as one).

## Effects

### Repo

```saga
effect Repo {..r} {
  fun run : Prepared a -> Result (Returned Dynamic) QueryError
  fun all : Prepared a -> Result (List a) DbError
  fun one : Prepared a -> Result (Maybe a) DbError
  fun exactly_one : Prepared a -> Result a DbError
  fun exec : Prepared Unit -> Result Int DbError
  fun transaction : (Unit -> Result a e needs {Repo, Rollback e, ..r}) -> Result a (TransactionError e)
}
```

A complete database repository. Production handlers capture their connection,
so application code performs queries and transactions through this one
connectionless capability. Applications with multiple databases can copy the
interface into distinct nominal effects with `neweffect`.

### QueryBuild

```saga
effect QueryBuild {
  fun from : Table cols -> cols
  fun bind_derived : DerivedTable scope -> scope
  fun define_cte : DerivedCte scope -> Table scope
  fun inner_join : Table cols -> (cols -> Expr) -> cols
  fun left_join : Table cols -> (cols -> Expr) -> Nullable cols
  fun distinct : Unit -> Unit
  fun distinct_on : List Group -> Unit
  fun where_ : Expr -> Unit
  fun group_by : List Group -> Unit
  fun having : Expr -> Unit
  fun order_by : List Order -> Unit
  fun limit : Int -> Unit
  fun offset : Int -> Unit
  fun peek_aliases : Unit -> Int
  fun commit_aliases : Int -> Unit
  fun relation_count : Unit -> Int
  fun push_relation : RelSpec -> Unit
}
```

The query-building DSL. Its operations are performed with `!` inside the
closure passed to `query`, in the order a SELECT reads.

## Handlers

### empty_repo

```saga
handler empty_repo for Repo
```

A deterministic repository for unit tests. It never opens a connection or
interprets SQL: reads are empty, writes affect zero rows, and transaction bodies
execute with ordinary rollback semantics.

## Functions

### repo_config

```saga
fun repo_config : Connection -> RepoConfig e
```

Begin configuring a production repository for `conn`. Logging is disabled until
`log_queries` is applied.

### log_queries

```saga
fun log_queries : QueryLogMode -> (QueryLog -> Unit needs {..e}) -> RepoConfig r -> RepoConfig e needs {..e}
```

Enable structured query logging. The sink may raise application-owned effects;
Kraken does not define or require an application logging effect.

### noop_prepared

```saga
fun noop_prepared : Prepared a
```

A no-op prepared statement: executing it touches no rows and returns none,
without hitting the database. Polymorphic in the row type, so it serves both
`Prepared Unit` (non-returning) and `Prepared row` (returning) empty batches.
Its `decode` is never invoked (there are no rows), so it just reports an error.

### build_repo

```saga
fun build_repo : RepoConfig e -> Handler Repo needs {..e}
```

Build a production repository from `RepoConfig`. The returned handler contains
saga_pgo's query and transaction handlers plus the configured statement logger.

### postgres_repo

```saga
fun postgres_repo : Connection -> Handler Repo
```

Build an unlogged production repository backed by `conn`. Equivalent to
`repo_config conn |> build_repo`.

### rejecting_repo

```saga
fun rejecting_repo : String -> Handler Repo
```

Build a test repository that panics as soon as any database operation is
attempted. Transaction callbacks still run, making this useful for asserting
that validation or authorization exits before touching the database.

### select

```saga
fun select : Projection a -> Select a
```

Name a query's result shape. The `!` verbs (`from!`, `where_!`, …) build the
query; `select` names what comes back, and its value's type determines the row
type `all`/`one` decode. It is the closing expression of a `query` /
`from_subquery` / `cte` / full-join body — pure, not an effect.

### query

```saga
fun query : (Unit -> Select row needs {QueryBuild}) -> Prepared row
```

Build a `Prepared` query from a builder closure. The closure performs
`QueryBuild` operations (`from!`, `inner_join!`, …) and *returns* a `select (…)`;
the type selected determines the row type that `all`/`one` will decode.

### full_join_query

```saga
fun full_join_query : Table colsA -> Table colsB -> (colsA -> colsB -> Expr) -> ((Nullable colsA, Nullable colsB) -> Select row needs {QueryBuild}) -> Prepared row
```

Build a FULL OUTER JOIN query between two tables. A full join is symmetric (no
"primary" table), so it's its own constructor rather than a chained join: it takes
both tables, the join `ON` (over their plain columns), and a body that receives
both as `Nullable` scopes — because either side can be absent. Selecting those
scopes therefore yields `Maybe row` on both, which is the honest type for a full
join (a row can be left-only, right-only, or matched).

This is sound by construction: the body never gets a non-null binder for these
tables, so there's no way to bind one non-null and have the full join silently
NULL it. The body is the ordinary `QueryBuild` DSL (add `where_!`, `order_by!`,
etc., then `select`); `from!` would panic (the FROM is already set). Reference a
scope's columns in further predicates via `Db.unwrap_cols`.

full_join_query employees departments
(fun e d -> Db.eq_col e.dept_id d.id)
(fun (emp, dept) -> select (
build Selection EmployeeDepartment {
employee: Db.read_nullable emp employee_row,
department: Db.read_nullable dept department_row,
}))

### from_subquery_as

```saga
fun from_subquery_as : (String -> scope) -> (Unit -> Select row needs {QueryBuild}) -> scope needs {QueryBuild}
```

Use a subquery as a derived table in `FROM`. Until projection literals can
synthesize scopes, pass a scope builder for the derived table's alias.

let t = from_subquery_as post_count_cols (fun () -> {
let p = from! posts
group_by! [Db.group p.author_id]
select (post_count_projection p)
})
where_! (Db.gt t.posts 5)
select (post_count_projection t)

The subquery's params are numbered in sequence by the outer query, and its own
tables get an `s`-prefixed alias so they never clash with the outer `t`-aliases.

### cte_as

```saga
fun cte_as : String -> (String -> scope) -> (Unit -> Select row needs {QueryBuild}) -> Table scope needs {QueryBuild}
```

Define a named CTE and get back a `Table` handle for it. The builder closure is
the same `from!`/`select` DSL as `from_subquery_as`; the body is hoisted into a
leading `WITH <name> AS (…)` and the handle is referenced by name.

let counts = cte_as "post_counts" post_count_cols (fun () -> {
let p = from! posts
group_by! [Db.group p.author_id]
select (post_count_projection p)
})
let c = from! counts
where_! (Db.gt c.posts 5)
select (post_count_projection c)

Renders `WITH post_counts AS (…) SELECT … FROM post_counts AS t0 WHERE …`. The
CTE's params are numbered in sequence (the `WITH` is rendered first), and its own
tables get an `s`-prefixed alias so they never clash with the outer `t`-aliases.

### map_prepared

```saga
fun map_prepared : (row -> out) -> Prepared row -> Prepared out
```

Map a prepared query's decoded rows through `transform`. The SQL and parameters
are unchanged; only the decoded result type changes. Useful for turning an
Map a decoded prepared row into another shape. Useful for adapting an
anonymous projection record into a named domain type.

### number_parts

```saga
fun number_parts : List SqlPart -> (String, List Value)
```

### exists

```saga
fun exists : (Unit -> a needs {QueryBuild}) -> Expr needs {QueryBuild}
```

A correlated `EXISTS (…)` subquery predicate. The builder closure uses the same
`from!` / `where_!` / … DSL; reference an outer table's columns directly inside it
for correlation (their aliases are captured at bind time). Subquery tables get an
`s`-prefixed alias, and alias numbering continues from the enclosing scope's
counter, so even a correlated subquery nested inside another never reuses (and
shadows) an enclosing alias.

where_! (Db.exists (fun () -> {
let p = from! posts
where_! (Db.eq_col p.author_id u.id)
}))

### not_exists

```saga
fun not_exists : (Unit -> a needs {QueryBuild}) -> Expr needs {QueryBuild}
```

The negation of `exists`: `NOT EXISTS (…)`.

### in_subquery

```saga
fun in_subquery : input -> (Unit -> col needs {QueryBuild}) -> Expr needs {QueryBuild} where {input: ToSql a, col: ToSql a}
```

`<input> IN (subquery)`. The subquery closure ends by *returning* the single
column to select (not via `select`); its element type must match `input`'s:

where_! (Db.in_subquery u.id (fun () -> {
let p = from! posts
where_! (Db.eq p.published True)
p.author_id
}))

### not_in_subquery

```saga
fun not_in_subquery : input -> (Unit -> col needs {QueryBuild}) -> Expr needs {QueryBuild} where {input: ToSql a, col: ToSql a}
```

The negation of `in_subquery`: `<input> NOT IN (subquery)`.

### scalar_subquery

```saga
fun scalar_subquery : (Unit -> col needs {QueryBuild}) -> Core.Sql a needs {QueryBuild} where {col: ToSql a, a: Core.PgType}
```

A scalar subquery used as a value: `(SELECT <col> FROM …)` wrapped as a `Sql a`,
so it's selectable and usable in comparisons (`Db.gt_sql u.age (scalar_subquery
…)`, `Db.eq_sql …`). The closure *returns* the single column (like `in_subquery`,
no `select`).

This variant types the result as non-null `Sql a`, so it is sound only when the
subquery is *guaranteed* to return exactly one row with a non-null value — an
ungrouped aggregate (`COUNT(*)` is always one row), or a lookup you've constrained
to one present row. If the subquery can match zero rows, the result is SQL NULL and
decoding fails at runtime; use `scalar_subquery_maybe` (which types that as
`Maybe a`) or wrap the call site in `Db.coalesce`.

### scalar_subquery_maybe

```saga
fun scalar_subquery_maybe : (Unit -> col needs {QueryBuild}) -> Core.Sql (Maybe a) needs {QueryBuild} where {col: ToSql a, a: Core.PgType}
```

Like `scalar_subquery`, but types the result as `Sql (Maybe a)` — the honest type
when the subquery can return zero rows (an empty result decodes to `Nothing`
instead of failing). This is the safe default; reach for `scalar_subquery` only
when the subquery provably yields one non-null row.

select (
build Selection {
id: Db.read u.id,
a_title: Db.read (Db.scalar_subquery_maybe (fun () -> {
let p = from! posts
where_! (Db.eq_col p.author_id u.id)
limit! 1
p.title
})),
})

### run

```saga
fun run : Prepared a -> Result (Returned Dynamic) QueryError needs {Repo}
```

Execute a prepared query and return its raw, undecoded rows through `Repo`.
Low-level: most callers want `all` or `one`, which also decode rows.

### all

```saga
fun all : Prepared a -> Result (List a) DbError needs {Repo}
```

Execute a prepared query and decode every returned row. When the query contains
preloaded relations, `all` runs one batched child query per relation level and
stitches the children into their parent rows without an N+1 query pattern.

### one

```saga
fun one : Prepared a -> Result (Maybe a) DbError needs {Repo}
```

Execute a prepared query and decode the first row, if one exists. For a query
with preloaded relations, children are loaded only for the retained row.

### exactly_one

```saga
fun exactly_one : Prepared a -> Result a DbError needs {Repo}
```

Execute a prepared query expecting exactly one row. Returns `ExpectedOneRow n`
before decoding or loading relations when the result count is not one.

### exec

```saga
fun exec : Prepared Unit -> Result Int DbError needs {Repo}
```

Execute a non-returning statement and return its affected-row count. Statements
with `RETURNING` should instead be decoded with `all`, `one`, or `exactly_one`.

### has_many

```saga
fun has_many : Table ccols -> (ccols -> Projection child) -> (pcols -> pk) -> (ccols -> ck) -> Relation pcols ccols child k where {k: Core.PgType + Eq, pk: ToSql k, ck: ToSql k}
```

Define a has-many relation: a parent-key column matched to the child's foreign-key
column. The generated child query selects each child paired with its FK
(`SELECT child_fk, <child cols> FROM child WHERE child_fk IN (keys)`) and groups the
result; nested relations on the child load too, since the child query runs through
the ordinary `all`. Consume with `preload` → `List child`.

### has_many_through

```saga
fun has_many_through : Table jcols -> Table ccols -> (ccols -> Projection child) -> (pcols -> pk) -> (jcols -> jpk) -> (jcols -> jck) -> (ccols -> ck) -> RelationThrough pcols jcols ccols child k link where {k: Core.PgType + Eq, link: Core.PgType, pk: ToSql k, jpk: ToSql k, jck: ToSql link, ck: ToSql link}
```

Define a many-to-many relation through a join table. The generated child query
selects each target child paired with the join row's parent foreign key:

SELECT join_parent_fk, child.*
FROM join_table
INNER JOIN child_table ON join_child_fk = child_key
WHERE join_parent_fk IN (...)

Consume with `preload` → `List child`. Define the inverse direction as another
relation with the parent/child tables and join-key accessors swapped.

### belongs_to

```saga
fun belongs_to : Table ccols -> (ccols -> Projection child) -> (pcols -> pk) -> (ccols -> ck) -> RelationOne pcols ccols child k where {k: Core.PgType + Eq, pk: ToSql k, ck: ToSql k}
```

Define a belongs-to relation: the parent holds the foreign key pointing at the
child's key (e.g. a post's `author_id` → a user's `id`). Consume with `preload`
→ `Maybe child`.

post_author = Db.belongs_to users users_row (fun p -> p.author_id) (fun u -> u.id)

### has_one

```saga
fun has_one : Table ccols -> (ccols -> Projection child) -> (pcols -> pk) -> (ccols -> ck) -> RelationOne pcols ccols child k where {k: Core.PgType + Eq, pk: ToSql k, ck: ToSql k}
```

Define a has-one relation: like `has_many` (the child holds the foreign key) but at
most one child per parent. Consume with `preload` → `Maybe child`.

### preload

```saga
fun preload : Relation pcols ccols child k -> pcols -> Preloaded (List child) needs {QueryBuild} where {k: Eq}
```

Pull a relation into the current query as a `select` field. The relation's declared
kind picks the result shape — `has_many` → `List child`, `belongs_to`/`has_one` →
`Maybe child` — so there's nothing to choose at the call site. The parent-key column
is added to the SELECT automatically, and the children are batch-loaded by
`all`/`one` after the main query — one extra query per relation, not N+1.

let u = from! users
let posts = preload authored_posts u      -- Preloaded (List Post)
select (
build Selection {
user: users_row u,
posts: Db.read_preloaded posts,
})

### preload_through

```saga
fun preload_through : RelationThrough pcols jcols ccols child k link -> pcols -> Preloaded (List child) needs {QueryBuild} where {k: Eq}
```

### preload_one

```saga
fun preload_one : RelationOne pcols ccols child k -> pcols -> Preloaded (Maybe child) needs {QueryBuild} where {k: Eq}
```

Pull a to-one relation into the current query, yielding `Maybe child`.

### preload_where

```saga
fun preload_where : Relation pcols ccols child k -> pcols -> (ccols -> Expr) -> Preloaded (List child) needs {QueryBuild} where {k: Eq}
```

Like `preload`, but scopes the loaded children with a predicate over the child's
columns — `AND`-ed into the generated child query's `WHERE`. Only matching children
are loaded and stitched; parents with none get `[]` (or `Nothing` for a to-one).

let posts = preload_where authored_posts u (fun p -> Db.eq p.published True)
select (
build Selection {
user: users_row u,
posts: Db.read_preloaded posts,
})

### preload_through_where

```saga
fun preload_through_where : RelationThrough pcols jcols ccols child k link -> pcols -> (ccols -> Expr) -> Preloaded (List child) needs {QueryBuild} where {k: Eq}
```

### preload_one_where

```saga
fun preload_one_where : RelationOne pcols ccols child k -> pcols -> (ccols -> Expr) -> Preloaded (Maybe child) needs {QueryBuild} where {k: Eq}
```

### transaction

```saga
fun transaction : (Unit -> Result a e needs {Repo, Rollback e, ..r}) -> Result a (TransactionError e) needs {Repo {..r}}
```

Run `body` inside a database transaction. Every Kraken operation the body
performs automatically joins the repository's transaction. The transaction
commits if `body` returns `Ok` and rolls back if it returns `Err`.

Body errors are returned as `RolledBack e`; failures before the body starts
are returned as `TransactionFailed QueryError`. `rollback! e` is available
inside the body for an early non-resuming rollback.

