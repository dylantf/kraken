-module(kraken_unsafe).
-export([from_dynamic/1, to_dynamic/1, monotonic_us/0, partial_apply/1, slice_all_null/3]).

from_dynamic(Value) ->
    Value.

%% Erase a value to `Dynamic`. On the BEAM everything is already dynamic, so this
%% is identity; it exists only to satisfy the Saga type checker at the relation
%% type-erasure boundary (parent keys and grouped children stored opaquely).
to_dynamic(Value) ->
    Value.

monotonic_us() ->
    erlang:monotonic_time(microsecond).

%% Saga types record constructors as curried functions, but nominal record
%% constructors may lower to a single BEAM fun with arity N. Projection decoding
%% feeds fields one at a time, so wrap any constructor in a unary collector that
%% calls the real fun only after enough values have arrived.
partial_apply(Fun) when is_function(Fun) ->
    partial_apply(Fun, []).

partial_apply(Fun, Args) ->
    {arity, Arity} = erlang:fun_info(Fun, arity),
    Count = length(Args),
    if
        Count < Arity ->
            fun(Next) -> partial_apply(Fun, Args ++ [Next]) end;
        Count == Arity ->
            wrap_result(apply(Fun, Args));
        true ->
            error({too_many_constructor_args, Arity, Count})
    end.

wrap_result(Result) when is_function(Result) ->
    partial_apply(Result);
wrap_result(Result) ->
    Result.

%% True when every column in [Offset, Offset + Width) of a result row is SQL
%% NULL. Rows come back as tuples or lists (0-indexed); pgo represents NULL as
%% the atom `null` (we also treat `nil`/`undefined` as null defensively).
slice_all_null(Offset, Width, Row) ->
    all_null(Offset, Offset + Width, Row).

all_null(I, End, _Row) when I >= End ->
    true;
all_null(I, End, Row) ->
    case is_null(elem(I, Row)) of
        true -> all_null(I + 1, End, Row);
        false -> false
    end.

elem(I, Row) when is_tuple(Row) -> element(I + 1, Row);
elem(I, Row) when is_list(Row) -> lists:nth(I + 1, Row).

is_null(null) -> true;
is_null(nil) -> true;
is_null(undefined) -> true;
is_null(_) -> false.
