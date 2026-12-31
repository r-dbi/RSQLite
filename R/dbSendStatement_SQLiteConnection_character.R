#' @rdname SQLiteConnection-class
#' @usage NULL
dbSendStatement_SQLiteConnection_character <- function(conn, statement, params = NULL, ...) {
  send_query(conn, statement, params, is_statement = TRUE, call = dbi_call(environment()))
}
#' @rdname SQLiteConnection-class
#' @export
setMethod("dbSendStatement", c("SQLiteConnection", "character"), dbSendStatement_SQLiteConnection_character)
