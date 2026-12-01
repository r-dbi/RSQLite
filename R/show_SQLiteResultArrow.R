#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
show_SQLiteResultArrow <- function(object) {
  cat("<SQLiteResultArrow>\n")
  res <- object@result
  if (!dbIsValid(res)) {
    cat("EXPIRED\n")
  } else {
    done <- if (dbHasCompleted(res)) "complete" else "incomplete"
    cat("  SQL  ", dbGetStatement(res), "\n", sep = "")
    cat("  ROWS Fetched: ", dbGetRowCount(res), " [", done, "]\n", sep = "")
  }
  invisible(NULL)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("show", "SQLiteResultArrow", show_SQLiteResultArrow)
