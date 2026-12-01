#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbColumnInfo_SQLiteResultArrow <- function(res, ...) {
  dbColumnInfo(res@result, ...)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbColumnInfo", "SQLiteResultArrow", dbColumnInfo_SQLiteResultArrow)
