#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbAppendTableArrow_SQLiteConnection <- function(conn, name, value, ...) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  rlang::check_installed("nanoarrow", call = call)
  name <- quote_table_name(conn, name, call = call)
  stream <- nanoarrow::as_nanoarrow_array_stream(value)
  schema <- nanoarrow::infer_nanoarrow_schema(stream)
  if (!identical(schema$format, "+s") || length(schema$children) == 0L) {
    rlang::abort(
      "`value` must be an Arrow stream of struct arrays with at least one column.",
      call = call
    )
  }
  columns <- names(schema$children)
  sql <- paste0(
    "INSERT INTO ", name, " (",
    paste(dbQuoteIdentifier(conn, columns), collapse = ", "),
    ") VALUES (",
    paste(rep("?", length(columns)), collapse = ", "),
    ")"
  )

  with_savepoint(
    conn,
    "dbAppendTableArrow",
    insert_arrow_stream(conn, sql, stream, schema, call)
  )
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbAppendTableArrow", "SQLiteConnection", dbAppendTableArrow_SQLiteConnection)

# Runs the INSERT `sql`, whose anonymous placeholders take the columns of
# `stream` by position, whatever their names, for each row of `stream`,
# whose schema is `schema`, and returns the number of rows inserted.
insert_arrow_stream <- function(conn, sql, stream, schema, call) {
  res <- send_query(conn, sql, NULL, is_statement = TRUE, call = call)
  on.exit(dbClearResult(res))

  if (all(arrow_schema_can_bind(schema))) {
    bind_arrow_columns(res, stream, schema, seq_along(schema$children), call = call)
    return(dbGetRowsAffected(res))
  }

  # A type that the Arrow bind can't bind, such as a decimal:
  # each chunk binds as the data frame that nanoarrow converts it to,
  # as with DBI's default method,
  # but with integer64 for 64-bit integers, which keeps their values.
  # Every type of RSQLite's own streams can be bound,
  # so this never reads a stream of this connection.
  on.exit(stream$release(), add = TRUE)
  ptype <- nanoarrow::infer_nanoarrow_ptype(schema)
  is_plain <- vlapply(schema$children, function(field) is.null(field$dictionary))
  ptype[arrow_integer_fields(schema) & is_plain] <- list(bit64::integer64())
  is_uint64 <- is_plain & vlapply(schema$children, function(field) {
    nanoarrow::nanoarrow_schema_parse(field)$type == "uint64"
  })
  rows <- 0L
  sets <- 0
  while (!is.null(chunk <- stream$get_next())) {
    check_uint64_params(chunk, schema, which(is_uint64), sets, call)
    params <- convert_arrow_columns(chunk, ptype)
    sets <- sets + chunk$length
    db_bind(res, factor_to_string(params), allow_named_superset = FALSE, call = call)
    rows <- rows + dbGetRowsAffected(res)
  }
  rows
}

# Fails as the Arrow bind fails for a uint64 value beyond the range of int64,
# for the columns `columns` of `chunk`, a struct array of the type `schema`,
# whose first row is the parameter set `sets` + 1.
# Checked on the array, before the conversion to integer64,
# where such a value wraps, or becomes NA for 2^63.
check_uint64_params <- function(chunk, schema, columns, sets, call) {
  for (k in columns) {
    found <- arrow_uint64_beyond_int64(chunk, schema, k - 1L)
    if (!is.null(found)) {
      message <- paste0(
        "Can't bind parameter ", k, " in row ", sprintf("%.0f", sets + found[[1]]),
        ": the value ", found[[2]], " is beyond the range of a signed 64-bit integer."
      )
      rethrow(signal_sqlite_error(message, 1L), call = call)
    }
  }
}

# The columns of `chunk`, a struct array, converted to the columns of `ptype`,
# as an unnamed list.
# Each column on its own, sliced as the struct array is:
# nanoarrow 0.9.0 doesn't apply the offset and length of a struct array
# to its children when it converts the struct array.
convert_arrow_columns <- function(chunk, ptype) {
  lapply(seq_along(chunk$children), function(k) {
    column <- chunk$children[[k]]
    if (chunk$offset != 0 || column$length != chunk$length) {
      column <- nanoarrow::nanoarrow_array_modify(
        column,
        list(offset = column$offset + chunk$offset, length = chunk$length)
      )
    }
    nanoarrow::convert_array(column, ptype[[k]])
  })
}
