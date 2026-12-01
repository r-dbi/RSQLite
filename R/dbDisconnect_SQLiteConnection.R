#' @rdname SQLite
#' @usage NULL
dbDisconnect_SQLiteConnection <- function(conn, ...) {
  connection_release(conn@ptr)
  # Once closed, so that a warning made an error leaves it closed
  flush_connection_warnings(conn)
  invisible(TRUE)
}
#' @rdname SQLite
#' @export
setMethod("dbDisconnect", "SQLiteConnection", dbDisconnect_SQLiteConnection)
