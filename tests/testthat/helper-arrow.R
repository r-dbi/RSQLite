# Helpers for the tests of the Arrow chunks of a result,
# see src/SqliteArrowChunkSink.h

# An in-memory connection, disconnected when `envir` exits
local_arrow_con <- function(envir = parent.frame()) {
  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con), envir = envir)
  con
}

# A result of `sql`, cleared when `envir` exits unless it was cleared before
local_arrow_result <- function(con, sql, envir = parent.frame()) {
  res <- dbSendQuery(con, sql)
  withr::defer(if (dbIsValid(res)) dbClearResult(res), envir = envir)
  res
}

# The next chunk of at most `n` rows of `res`, all of them for -1,
# as a nanoarrow_array of a struct type
fetch_arrow_chunk <- function(res, n = -1L) {
  result_fetch_arrow_chunk(res@ptr, n)
}

# The Arrow format of each column of a chunk, by column name
arrow_formats <- function(chunk) {
  schema <- nanoarrow::infer_nanoarrow_schema(chunk)
  vapply(schema$children, function(child) child$format, character(1))
}

# The values of a chunk as a data frame:
# int64 columns as `int64`, double by default, and the null type as logical
arrow_values <- function(chunk, int64 = double()) {
  ptype <- lapply(arrow_formats(chunk), function(format) {
    switch(format, l = int64, g = double(), n = logical())
  })
  ptype <- structure(ptype, class = "data.frame", row.names = integer())
  nanoarrow::convert_array(chunk, ptype)
}

# Integer and logical columns of a data frame as double,
# so that values compare across the types that a fetch gives a column:
# dbFetch() reads integers as R integers, where a chunk has int64,
# and NULL without a declared type as logical, where a chunk has the null type
as_double_columns <- function(df) {
  df[] <- lapply(df, function(x) {
    if (is.logical(x) || is.integer(x)) as.double(x) else x
  })
  df
}

# Fetches `sql` in chunks of `ns` rows through Arrow, and again with dbFetch()
# on a separate result, and expects the same values as double,
# dbHasCompleted() and dbGetRowCount() after each chunk;
# int64 columns as `int64`, as for arrow_values().
# Returns the Arrow chunks.
expect_same_chunks <- function(con, sql, ns, int64 = double()) {
  res <- dbSendQuery(con, sql)
  expected <- lapply(ns, function(n) {
    list(
      values = as_double_columns(dbFetch(res, n)),
      completed = dbHasCompleted(res),
      rows = dbGetRowCount(res)
    )
  })
  dbClearResult(res)

  res <- dbSendQuery(con, sql)
  on.exit(dbClearResult(res))
  chunks <- list()
  actual <- lapply(ns, function(n) {
    chunk <- fetch_arrow_chunk(res, n)
    chunks[[length(chunks) + 1L]] <<- chunk
    list(
      values = as_double_columns(arrow_values(chunk, int64)),
      completed = dbHasCompleted(res),
      rows = dbGetRowCount(res)
    )
  })
  expect_equal(actual, expected)
  invisible(chunks)
}
