#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbReadTableArrow_SQLiteConnection <- function(conn, name, ..., schema = NULL) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  name <- quote_table_name(conn, name, call = call)
  # The errors about `schema` name the call of the user, as in dbGetQueryArrow()
  withCallingHandlers(
    dbGetQueryArrow(conn, paste0("SELECT * FROM ", name), schema = schema),
    RSQLite_error_schema = function(cnd) {
      cnd$call <- call
      stop(cnd)
    }
  )
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbReadTableArrow", "SQLiteConnection", dbReadTableArrow_SQLiteConnection)
