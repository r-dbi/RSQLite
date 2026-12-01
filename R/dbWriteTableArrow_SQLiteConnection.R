#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbWriteTableArrow_SQLiteConnection <- function(conn, name, value, ...,
                                               append = FALSE, overwrite = FALSE,
                                               temporary = FALSE) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  check_flag(append, call = call)
  check_flag(overwrite, call = call)
  check_flag(temporary, call = call)
  if (overwrite && append) {
    rlang::abort("`overwrite` and `append` can't both be `TRUE`.", call = call)
  }
  name <- quote_table_name(conn, name, call = call)
  stream <- nanoarrow::as_nanoarrow_array_stream(value)

  savepoint_id <- get_savepoint_id("dbWriteTableArrow")
  dbBegin(conn, name = savepoint_id)
  on.exit(dbRollback(conn, name = savepoint_id))

  found <- dbExistsTable(conn, name)
  if (found && !overwrite && !append) {
    rlang::abort(paste0(
      "Table ", name, " exists in database, and both `overwrite` and `append` are `FALSE`."
    ), call = call)
  }
  if (found && overwrite) {
    dbRemoveTable(conn, name)
  }
  if (!found || overwrite) {
    dbCreateTableArrow(conn, name, stream, temporary = temporary)
  }
  dbAppendTableArrow(conn, name, stream)

  dbCommit(conn, name = savepoint_id)
  on.exit(NULL)
  invisible(TRUE)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbWriteTableArrow", "SQLiteConnection", dbWriteTableArrow_SQLiteConnection)
