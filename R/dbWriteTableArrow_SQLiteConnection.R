#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbWriteTableArrow_SQLiteConnection <- function(conn, name, value, ...,
                                               append = FALSE, overwrite = FALSE,
                                               temporary = FALSE) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  rlang::check_installed("nanoarrow", call = call)
  check_flag(append, call = call)
  check_flag(overwrite, call = call)
  check_flag(temporary, call = call)
  if (overwrite && append) {
    rlang::abort("`overwrite` and `append` can't both be `TRUE`.", call = call)
  }
  name <- quote_table_name(conn, name, call = call)
  stream <- nanoarrow::as_nanoarrow_array_stream(value)

  with_savepoint(conn, "dbWriteTableArrow", {
    found <- dbExistsTable(conn, name)
    if (found && !overwrite && !append) {
      rlang::abort(paste0(
        "Table ", name, " exists in database, and both `overwrite` and `append` are `FALSE`."
      ), call = call)
    }
    if (found && overwrite) {
      # The stream may read the table that is dropped,
      # as the stream of dbReadTableArrow() on it does,
      # which would keep SQLite from dropping it:
      # as for the bind, see bind_arrow_columns(),
      # the stream is read to its end first while a statement of the connection reads
      if (connection_statement_reading(conn@ptr)) {
        stream <- read_stream_first(stream, nanoarrow::infer_nanoarrow_schema(stream))
      }
      dbRemoveTable(conn, name)
    }
    if (!found || overwrite) {
      dbCreateTableArrow(conn, name, stream, temporary = temporary)
    }
    dbAppendTableArrow(conn, name, stream)
  })
  invisible(TRUE)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbWriteTableArrow", "SQLiteConnection", dbWriteTableArrow_SQLiteConnection)
