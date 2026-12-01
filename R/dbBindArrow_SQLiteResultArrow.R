#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbBindArrow_SQLiteResultArrow <- function(res, params, ...) {
  dbBindArrow(res@result, params)
  invisible(res)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbBindArrow", "SQLiteResultArrow", dbBindArrow_SQLiteResultArrow)

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbBindArrow_SQLiteResult <- function(res, params, ...) {
  bind_arrow_stream(res, params)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbBindArrow", "SQLiteResult", dbBindArrow_SQLiteResult)
