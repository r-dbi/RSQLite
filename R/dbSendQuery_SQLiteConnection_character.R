#' @rdname SQLiteConnection-class
#' @usage NULL
dbSendQuery_SQLiteConnection_character <- function(conn, statement, params = NULL, ...) {
  send_query(conn, statement, params, is_statement = FALSE, call = dbi_call(environment()))
}
#' @rdname SQLiteConnection-class
#' @export
setMethod("dbSendQuery", c("SQLiteConnection", "character"), dbSendQuery_SQLiteConnection_character)

# `is_statement` is `TRUE` for `dbSendStatement()`:
# a statement that writes then runs to the end in `dbBind()`, or right away without parameters,
# also if it returns rows, which are dropped.
# `call` is the DBI method that sends, for the call of an RSQLite_error.
send_query <- function(conn, statement, params, is_statement, call) {
  statement <- enc2utf8(statement)
  flush_connection_warnings(conn)

  if (!is.null(conn@ref$result)) {
    warning("Closing open result set, pending rows", call. = FALSE)
    dbClearResult(conn@ref$result)
    stopifnot(is.null(conn@ref$result))
  }

  rs <- new("SQLiteResult",
    sql = statement,
    ptr = rethrow(result_create(conn@ptr, statement, is_statement), call = call),
    conn = conn,
    bigint = conn@bigint
  )
  on.exit(dbClearResult(rs), add = TRUE)

  if (!is.null(params)) {
    dbBind(rs, params)
  }
  on.exit(NULL, add = FALSE)

  conn@ref$result <- rs
  rs
}
