#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbColumnInfo_SQLiteResultArrow <- function(res, ...) {
  # The schema of a stream reads the first chunk, which decides the types,
  # and the result keeps it for the next fetch, see read_arrow_stream()
  stream <- rethrow(read_arrow_stream(res@result, arrow_chunk_rows, res@request$schema))
  on.exit(stream$release())
  schema <- stream$get_schema()
  ptype <- nanoarrow::infer_nanoarrow_ptype(schema)
  data.frame(
    name = names(ptype),
    type = vapply(ptype, arrow_column_type, character(1)),
    row.names = NULL,
    stringsAsFactors = FALSE
  )
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbColumnInfo", "SQLiteResultArrow", dbColumnInfo_SQLiteResultArrow)

# The R type that nanoarrow converts a column to, named as dbColumnInfo() names
# the types of dbFetch(): the class, or the type of a vector without one,
# and "logical" for the null type, which nanoarrow converts to NA
arrow_column_type <- function(ptype) {
  if (inherits(ptype, "vctrs_unspecified")) {
    return("logical")
  }
  if (is.object(ptype)) {
    return(class(ptype)[[1]])
  }
  typeof(ptype)
}
