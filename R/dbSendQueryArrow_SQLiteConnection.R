#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbSendQueryArrow_SQLiteConnection <- function(conn, statement, params = NULL, ...) {
  res <- send_query(conn, statement, NULL, is_statement = FALSE, call = dbi_call(environment()))
  on.exit(dbClearResult(res), add = TRUE)
  # Before the bind, which may read rows;
  # the Arrow fetches type integers as dbFetch() does for `bigint`
  result_claim_arrow(res@ptr, res@bigint)
  if (!is.null(params)) {
    bind_arrow_params(res, params)
  }
  on.exit(NULL, add = FALSE)
  new("SQLiteResultArrow", result = res)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbSendQueryArrow", "SQLiteConnection", dbSendQueryArrow_SQLiteConnection)
