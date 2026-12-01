#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbFetchArrow_SQLiteResultArrow <- function(res, schema = NULL, ...) {
  request_arrow_schema(res, schema, dbi_call(environment()))
  rethrow(read_arrow_stream(res@result, arrow_chunk_rows, res@request$schema))
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbFetchArrow", "SQLiteResultArrow", dbFetchArrow_SQLiteResultArrow)
