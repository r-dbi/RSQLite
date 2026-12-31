# The rows of the result `res` as a nanoarrow_array_stream,
# fetched lazily in Arrow chunks of at most `n` rows, all of them for -1:
# each get_next() fetches the next chunk as fetch_arrow_chunk_warn() does,
# with its warnings, and fails with its errors,
# see src/SqliteArrowStream.cpp.
# get_schema() reads the first chunk, which decides the types,
# and keeps it for the first get_next().
# The stream reads the current execution of `res`,
# and fails once `res` is bound to new parameters or cleared.
# It holds `res` until it has ended, failed or been released:
# the garbage collector doesn't end it, and neither does dbDisconnect(),
# which leaves the database open for it.
# Another thread may read it, as arrow's scanner or Acero do:
# R's calls on `res` fail at once meanwhile, and the warnings about the values
# come on R's main thread later, see src/SqliteArrowStream.cpp.
# A stream still held when RSQLite is unloaded crashes R once it is released,
# as a chunk or a connection does (#954).
# Creating it claims `res` for Arrow fetches, see abort_fetch_kind().
# `schema`, a nanoarrow_schema of a struct type, requests the types
# of the columns by position, as for fetch_arrow_chunk_warn();
# so does the list of resolve_arrow_schema(), with NULL for a column to infer.
# Called by dbFetchArrow() and dbGetQueryArrow(), see ?"SQLiteResultArrow-class",
# whose `schema` argument resolve_arrow_schema() turns into such a list.
read_arrow_stream <- function(res, n = 65536L, schema = NULL) {
  if (
    !is.numeric(n) || length(n) != 1 || is.na(n) ||
      !(n == -1 || (n >= 1 && n <= .Machine$integer.max && n == trunc(n)))
  ) {
    rlang::abort("`n` must be a positive whole number, or -1 for all rows.")
  }
  flush_thread_warnings(res@ptr)
  result_create_arrow_stream(res@ptr, as.integer(n), schema)
}

# Raises the warnings about the values of a chunk that an Arrow stream hands out,
# see warn_coercions() in src/SqliteArrowStream.cpp.
# Returns NULL, or the message of an error or interrupt that stopped the warnings,
# such as a warning made an error with options(warn = 2):
# the stream fails with it, and the handlers further out don't see it.
# Saves the message of each condition in `conditions$message`:
# the stream fails with the last one when a jump leaves this function,
# as a handler further out that exits does.
warn_coercions_stream <- function(coercions, conditions) {
  tryCatch(
    withCallingHandlers(
      {
        warn_coercions(coercions)
        NULL
      },
      condition = function(cnd) {
        conditions$message <- stream_condition_message(cnd)
      }
    ),
    error = stream_condition_message,
    interrupt = stream_condition_message
  )
}

# NA for an interrupt, which has no message:
# the stream supplies one, see condition_message() in src/SqliteArrowStream.cpp
stream_condition_message <- function(cnd) {
  if (inherits(cnd, "interrupt")) {
    return(NA_character_)
  }
  conditionMessage(cnd)
}
