#' @rdname SQLite
#' @usage NULL
dbDisconnect_SQLiteConnection <- function(conn, ...) {
  flush_connection_warnings(conn)
  connection_release(conn@ptr)
  invisible(TRUE)
}
#' @rdname SQLite
#' @export
setMethod("dbDisconnect", "SQLiteConnection", dbDisconnect_SQLiteConnection)
