#' @rdname SQLiteResult-class
#' @usage NULL
dbFetch_SQLiteResult <- function(res, n = -1, ...,
                                 row.names = FALSE) {
  if (missing(row.names)) {
    row.names <- row_names_default("RSQLite::row.names.query")
  }
  row.names <- compatRowNames(row.names)
  if (length(n) != 1) stopc("`n` must be scalar")
  if (is.na(n)) {
    n <- 256L
  } else if (n < -1) {
    stopc("`n` must be nonnegative or -1")
  }
  if (is.infinite(n)) n <- -1
  if (trunc(n) != n) stopc("`n` must be a whole number")
  # Also for the rows in the condition of an SQLite error, see ?"RSQLite-conditions"
  convert_rows <- function(ret) {
    ret <- convert_bigint(ret, res@bigint)
    sqlColumnToRownames(ret, row.names)
  }
  flush_thread_warnings(res@ptr)
  ret <- rethrow(
    check_fetch_error(result_fetch(res@ptr, n = n)),
    rows = convert_rows
  )
  convert_rows(ret)
}
#' @rdname SQLiteResult-class
#' @export
setMethod("dbFetch", "SQLiteResult", dbFetch_SQLiteResult)
