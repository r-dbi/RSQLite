# The rows of the result `res` as a nanoarrow_array_stream,
# fetched lazily in Arrow chunks of at most `n` rows, all of them for -1:
# each get_next() fetches the next chunk as fetch_arrow_chunk_warn() does,
# with its warnings, and fails with its errors,
# see src/SqliteArrowStream.cpp.
# get_schema() reads the first chunk, which decides the types,
# and keeps it for the first get_next().
# The stream reads the current execution of `res`,
# and fails once `res` is bound to new parameters or cleared.
# Creating it claims `res` for Arrow fetches, see abort_fetch_kind().
# Internal for now: no DBI method calls it yet.
read_arrow_stream <- function(res, n = 65536L) {
  if (
    !is.numeric(n) || length(n) != 1 || is.na(n) ||
      !(n == -1 || (n >= 1 && n <= .Machine$integer.max && n == trunc(n)))
  ) {
    rlang::abort("`n` must be a positive whole number, or -1 for all rows.")
  }
  result_create_arrow_stream(res@ptr, as.integer(n))
}
