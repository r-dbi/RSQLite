#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
show_SQLiteResultArrow <- function(object) {
  cat("<SQLiteResultArrow>\n")
  res <- object@result
  if (!dbIsValid(res)) {
    cat("EXPIRED\n")
    return(invisible(NULL))
  }
  cat("  SQL  ", res@sql, "\n", sep = "")
  # Without the warnings that dbHasCompleted() raises,
  # and without the error while another thread reads a stream of the result,
  # which has no class of its own, see DbResult::Hold
  rows <- tryCatch(
    list(result_rows_fetched(res@ptr), result_has_completed(res@ptr)),
    error = function(e) {
      if (!startsWith(conditionMessage(e), "Can't use a result while another thread reads")) {
        stop(e)
      }
      NULL
    }
  )
  if (is.null(rows)) {
    cat("  ROWS in use by another thread\n")
  } else {
    done <- if (rows[[2]]) "complete" else "incomplete"
    cat("  ROWS Fetched: ", rows[[1]], " [", done, "]\n", sep = "")
  }
  invisible(NULL)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("show", "SQLiteResultArrow", show_SQLiteResultArrow)
