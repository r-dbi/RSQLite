#' @rdname SQLiteResult-class
#' @usage NULL
dbHasCompleted_SQLiteResult <- function(res, ...) {
  flush_thread_warnings(res@ptr)
  result_has_completed(res@ptr)
}
#' @rdname SQLiteResult-class
#' @export
setMethod("dbHasCompleted", "SQLiteResult", dbHasCompleted_SQLiteResult)
