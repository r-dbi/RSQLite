#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbFetchArrowChunk_SQLiteResultArrow <- function(res, ...) {
  rethrow(fetch_arrow_chunk_warn(res@result@ptr, arrow_chunk_rows))
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbFetchArrowChunk", "SQLiteResultArrow", dbFetchArrowChunk_SQLiteResultArrow)
