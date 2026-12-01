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
  ptype <- nanoarrow::infer_nanoarrow_ptype(schema)
  is_integer <- arrow_integer_fields(schema) &
    vlapply(schema$children, function(field) is.null(field$dictionary))
  ptype[is_integer] <- list(bit64::integer64())
  rows <- 0L
  while (!is.null(chunk <- stream$get_next())) {
    params <- factor_to_string(unname(as.list(nanoarrow::convert_array(chunk, ptype))))
    db_bind(res, params, allow_named_superset = FALSE, call = call)
    rows <- rows + dbGetRowsAffected(res)
  }
  stream$release()
  rows
}
