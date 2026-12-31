#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbGetQueryArrow_SQLiteConnection <- function(conn, statement, params = NULL, schema = NULL, ..., immediate = NULL) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  # The errors about `schema` name the call of the user
  res <- withCallingHandlers(
    dbSendQueryArrow(conn, statement, params = params, schema = schema),
    RSQLite_error_schema = function(cnd) {
      cnd$call <- call
      stop(cnd)
    }
  )
  on.exit(dbClearResult(res), add = TRUE)
  stream <- dbFetchArrow(res)
  # Not cleared, which would end the stream before it is read:
  # the stream holds the result until it has ended, failed or been released,
  # and frees the statement then, see ?"SQLiteResultArrow-class"
  hand_over_result(res@result)
  on.exit(NULL, add = FALSE)
  stream
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbGetQueryArrow", "SQLiteConnection", dbGetQueryArrow_SQLiteConnection)

# Drops R's share of the SQLiteResult `res` without clearing it,
# so that only the Arrow streams that hold it keep it,
# see result_drop_r_share(), and the connection forgets it.
# `res` is invalid afterwards.
hand_over_result <- function(res) {
  flush_thread_warnings(res@ptr)
  result_drop_r_share(res@ptr)
  if (identical(res@conn@ref$result, res)) {
    res@conn@ref$result <- NULL
  }
}
