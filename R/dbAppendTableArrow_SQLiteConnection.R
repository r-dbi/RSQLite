#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbAppendTableArrow_SQLiteConnection <- function(conn, name, value, ...) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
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

  savepoint_id <- get_savepoint_id("dbAppendTableArrow")
  dbBegin(conn, name = savepoint_id)
  on.exit(dbRollback(conn, name = savepoint_id))

  if (all(arrow_schema_can_bind(schema))) {
    res <- send_query(conn, sql, NULL, is_statement = TRUE, call = call)
    on.exit(dbClearResult(res), add = TRUE, after = FALSE)
    # The placeholders take the columns by position, whatever their names
    bind_arrow_columns(res, stream, schema, seq_along(columns), call = call)
    rows <- dbGetRowsAffected(res)
    dbClearResult(res)
    on.exit(dbRollback(conn, name = savepoint_id))
  } else {
    # A type that the Arrow bind can't bind, such as a decimal,
    # through the data frame of each chunk as DBI's default method does.
    # Every type of RSQLite's own streams can be bound,
    # so this path never reads a stream of this connection.
    rows <- callNextMethod(conn, name, stream)
  }

  dbCommit(conn, name = savepoint_id)
  on.exit(NULL)
  rows
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbAppendTableArrow", "SQLiteConnection", dbAppendTableArrow_SQLiteConnection)
