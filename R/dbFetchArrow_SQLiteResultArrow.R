#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbFetchArrow_SQLiteResultArrow <- function(res, ...) {
  read_arrow_stream(res@result, arrow_chunk_rows)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbFetchArrow", "SQLiteResultArrow", dbFetchArrow_SQLiteResultArrow)
