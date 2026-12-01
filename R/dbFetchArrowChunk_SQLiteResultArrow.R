#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbFetchArrowChunk_SQLiteResultArrow <- function(res, schema = NULL, ...) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  request_arrow_schema(res, schema, call)
  rethrow(fetch_arrow_chunk_warn(res@result@ptr, arrow_chunk_rows, res@request$schema))
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbFetchArrowChunk", "SQLiteResultArrow", dbFetchArrowChunk_SQLiteResultArrow)
