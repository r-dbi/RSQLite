# a schema of a later fetch replaces the request, and must match the fixed types

    Code
      dbFetchArrowChunk(res, schema = nanoarrow::na_struct(list(x = nanoarrow::na_int16())))
    Condition
      Error in `dbFetchArrowChunk()`:
      ! Can't request other Arrow types than those that the first chunk of this execution has fixed, as for column 1 (`x`).
    Code
      dbFetchArrow(res, schema = nanoarrow::na_struct(list(y = nanoarrow::na_int64())))
    Condition
      Error in `dbFetchArrow()`:
      ! Can't request other Arrow types than those that the first chunk of this execution has fixed, as for column 2 (`y`).

# while a stream exists before the first chunk, a schema must request its types

    Code
      dbFetchArrow(res, schema = nanoarrow::na_struct(list(b = nanoarrow::na_large_string())))
    Condition
      Error in `dbFetchArrow()`:
      ! Can't request other Arrow types than those of a stream of this execution, as for column 2 (`b`).

# the read methods refuse arguments they don't use

    Code
      dbSendQueryArrow(con, "SELECT 1", schmea = NULL)
    Condition
      Error in `dbSendQueryArrow()`:
      ! `...` must be empty.
      x Problematic argument:
      * schmea = NULL
    Code
      dbGetQueryArrow(con, "SELECT 1", schmea = NULL)
    Condition
      Error in `dbGetQueryArrow()`:
      ! `...` must be empty.
      x Problematic argument:
      * schmea = NULL
    Code
      dbReadTableArrow(con, "t", schmea = NULL)
    Condition
      Error in `dbReadTableArrow()`:
      ! `...` must be empty.
      x Problematic argument:
      * schmea = NULL
    Code
      dbFetchArrow(res, schmea = NULL)
    Condition
      Error in `dbFetchArrow()`:
      ! `...` must be empty.
      x Problematic argument:
      * schmea = NULL
    Code
      dbFetchArrowChunk(res, schmea = NULL)
    Condition
      Error in `dbFetchArrowChunk()`:
      ! `...` must be empty.
      x Problematic argument:
      * schmea = NULL

# a schema that the result can't take fails before any row is read

    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = "x")
    Condition
      Error in `dbSendQueryArrow()`:
      ! `schema` must be an Arrow schema, or an object that `nanoarrow::as_nanoarrow_schema()` converts to one.
      Caused by error in `UseMethod()`:
      ! no applicable method for 'as_nanoarrow_schema' applied to an object of class "character"
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = int8)
    Condition
      Error in `dbSendQueryArrow()`:
      ! `schema` must be an Arrow schema of a struct type, not of type int8.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(int8, int8)))
    Condition
      Error in `dbSendQueryArrow()`:
      ! `schema` has 2 fields without names, the result has 3 columns.
      i Fields without names take the columns by position, one field for each column.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(a = int8, int8)))
    Condition
      Error in `dbSendQueryArrow()`:
      ! The fields of `schema` must all have names or all have none.
      i Fields with names take the columns of those names, fields without names take all columns by position.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(a = int8, z = int8, y = int8)))
    Condition
      Error in `dbSendQueryArrow()`:
      ! `schema` names columns that the result doesn't have: `z`, `y`.
      i The result has the columns `a`, `b`, `b2`.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(b = int8, b = int8)))
    Condition
      Error in `dbSendQueryArrow()`:
      ! `schema` has more than one field named `b`.
    Code
      dbSendQueryArrow(con, "SELECT 1 AS a, 2 AS a", schema = nanoarrow::na_struct(
        list(a = int8)))
    Condition
      Error in `dbSendQueryArrow()`:
      ! The result has more than one column named `a`.
      i Request their types with fields without names, which take the columns by position.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(b = nanoarrow::na_half_float())))
    Condition
      Error in `dbSendQueryArrow()`:
      ! Can't build Arrow arrays of type half_float, requested for column 2.
    Code
      dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(b = nanoarrow::na_decimal128(10, 2))))
    Condition
      Error in `dbSendQueryArrow()`:
      ! Can't build Arrow arrays of type decimal128(10, 2), requested for column 2.
    Code
      dbGetQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(
        list(z = int8)))
    Condition
      Error in `dbGetQueryArrow()`:
      ! `schema` names a column that the result doesn't have: `z`.
      i The result has the columns `a`, `b`, `b2`.

