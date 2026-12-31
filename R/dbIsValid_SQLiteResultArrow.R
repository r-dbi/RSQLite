#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbIsValid_SQLiteResultArrow <- function(dbObj, ...) {
  dbIsValid(dbObj@result)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbIsValid", "SQLiteResultArrow", dbIsValid_SQLiteResultArrow)
