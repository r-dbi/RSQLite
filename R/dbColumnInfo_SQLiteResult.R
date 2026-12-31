#' @rdname SQLiteResult-class
#' @usage NULL
dbColumnInfo_SQLiteResult <- function(res, ...) {
  flush_thread_warnings(res@ptr)
  df <- result_column_info(res@ptr)
  df
}
#' @rdname SQLiteResult-class
#' @export
setMethod("dbColumnInfo", "SQLiteResult", dbColumnInfo_SQLiteResult)
