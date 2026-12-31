#' @rdname SQLiteResult-class
#' @usage NULL
dbGetRowCount_SQLiteResult <- function(res, ...) {
  flush_thread_warnings(res@ptr)
  result_rows_fetched(res@ptr)
}
#' @rdname SQLiteResult-class
#' @export
setMethod("dbGetRowCount", "SQLiteResult", dbGetRowCount_SQLiteResult)
