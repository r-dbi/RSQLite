#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbSendQueryArrow_SQLiteConnection <- function(conn, statement, params = NULL, schema = NULL, ..., immediate = NULL) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  res <- send_query(conn, statement, NULL, is_statement = FALSE, call = call)
  on.exit(dbClearResult(res), add = TRUE)
  out <- new("SQLiteResultArrow", result = res, request = new.env(parent = emptyenv()))
  # Before the claim, so that a refused schema leaves the result as it was
  request_arrow_schema(out, schema, call)
  # Before the bind, which may read rows;
  # the Arrow fetches type integers as dbFetch() does for `bigint`
  result_claim_arrow(res@ptr, res@bigint)
  if (!is.null(params)) {
    bind_arrow_params(res, params)
  }
  on.exit(NULL, add = FALSE)
  out
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbSendQueryArrow", "SQLiteConnection", dbSendQueryArrow_SQLiteConnection)
