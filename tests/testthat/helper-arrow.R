# Helpers for the tests of the Arrow chunks of a result,
# see src/SqliteArrowChunkSink.h

# An in-memory connection with the options in `...`,
# disconnected when `envir` exits
local_arrow_con <- function(..., envir = parent.frame()) {
  con <- dbConnect(SQLite(), ":memory:", ...)
  withr::defer(dbDisconnect(con), envir = envir)
  con
}

# A result of `sql`, cleared when `envir` exits unless it was cleared before
local_arrow_result <- function(con, sql, envir = parent.frame()) {
  res <- dbSendQuery(con, sql)
  withr::defer(if (dbIsValid(res)) dbClearResult(res), envir = envir)
  res
}

# A result of dbSendQueryArrow() for `sql`,
# cleared when `envir` exits unless it was cleared before
local_arrow_query <- function(con, sql, envir = parent.frame()) {
  res <- dbSendQueryArrow(con, sql)
  withr::defer(if (dbIsValid(res)) dbClearResult(res), envir = envir)
  res
}

# The first chunk of dbFetchArrowChunk() for `sql`, with its warnings
fetch_first_arrow_chunk <- function(con, sql) {
  res <- dbSendQueryArrow(con, sql)
  on.exit(dbClearResult(res))
  dbFetchArrowChunk(res)
}

# The next chunk of at most `n` rows of `res`, all of them for -1,
# as a nanoarrow_array of a struct type,
# with the warnings about the values that the column types changed,
# and the column types that `schema` requests, if any
fetch_arrow_chunk <- function(res, n = -1L, schema = NULL) {
  fetch_arrow_chunk_warn(res@ptr, n, schema)
}

# Evaluates `expr`, expects its warnings to be `messages` in this order,
# and returns its value
expect_warnings <- function(expr, messages = character()) {
  actual <- character()
  value <- withCallingHandlers(
    expr,
    warning = function(w) {
      actual <<- c(actual, conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(actual, messages)
  invisible(value)
}

# The Arrow format of each column of a chunk, by column name
arrow_formats <- function(chunk) {
  schema <- nanoarrow::infer_nanoarrow_schema(chunk)
  vapply(schema$children, function(child) child$format, character(1))
}

# The Arrow format of each child of a struct schema, by name
schema_formats <- function(schema) {
  vapply(schema$children, function(child) child$format, character(1))
}

# The values of a chunk as a data frame:
# int64 columns as `int64`, double by default, the null type as logical,
# utf8 as character, binary as blob, date32 as Date, time64 as hms
# and timestamp as POSIXct in UTC, as dbFetch() returns them
arrow_values <- function(chunk, int64 = double()) {
  ptype <- lapply(arrow_formats(chunk), function(format) {
    switch(
      format,
      l = int64,
      g = double(),
      n = logical(),
      u = character(),
      z = blob::blob(),
      tdD = structure(double(), class = "Date"),
      ttu = hms::hms(),
      "tsu:UTC" = .POSIXct(double(), tz = "UTC")
    )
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

# Expects `chunk` to pass nanoarrow's full validation,
# which reading it back from the Arrow IPC format runs,
# and its utf8 values to be valid UTF-8, which nanoarrow doesn't check;
# converting a value with a NUL byte to R fails.
# Skips the calling test with nanoarrow before 0.6.0, which can't write IPC,
# rather than letting the validation pass unchecked
expect_valid_chunk <- function(chunk) {
  skip_if(
    utils::packageVersion("nanoarrow") < "0.6.0",
    "nanoarrow 0.6.0 or later is needed to validate Arrow chunks"
  )
  path <- withr::local_tempfile()
  nanoarrow::write_nanoarrow(chunk, path)
  stream <- nanoarrow::read_nanoarrow(path)
  expect_equal(stream$get_next()$length, chunk$length)
  stream$release()

  for (child in chunk$children[arrow_formats(chunk) == "u"]) {
    expect_true(all(validUTF8(nanoarrow::convert_array(child, character()))))
  }
}

# Fetches `sql` in chunks of `ns` rows through Arrow, and again with dbFetch()
# on a separate result, and expects the same values as double,
# dbHasCompleted() and dbGetRowCount() after each chunk, and valid chunks;
# int64 columns as `int64`, as for arrow_values().
# With `mixed = TRUE`, dbFetch() may warn of a column of mixed types,
# with `invalid_utf8 = TRUE`, of values that aren't valid UTF-8
# on a connection with `check_utf8 = TRUE`,
# and with `unparsable = TRUE`, of dates and times that it can't convert.
# The Arrow chunks must warn with `warnings`, all of them in this order.
# Returns the Arrow chunks.
expect_same_chunks <- function(
  con,
  sql,
  ns,
  int64 = double(),
  mixed = FALSE,
  invalid_utf8 = FALSE,
  unparsable = FALSE,
  warnings = character()
) {
  res <- dbSendQuery(con, sql)
  expected <- lapply(ns, function(n) {
    values <- withCallingHandlers(
      dbFetch(res, n),
      warning = function(w) {
        message <- conditionMessage(w)
        if (
          (mixed && grepl("mixed type", message)) ||
            (invalid_utf8 && grepl("not valid UTF-8", message)) ||
            (unparsable && grepl("NA is returned", message))
        ) {
          invokeRestart("muffleWarning")
        }
      }
    )
    list(
      values = as_double_columns(values),
      completed = dbHasCompleted(res),
      rows = dbGetRowCount(res)
    )
  })
  dbClearResult(res)

  res <- dbSendQuery(con, sql)
  on.exit(dbClearResult(res))
  chunks <- list()
  actual <- expect_warnings(lapply(ns, function(n) {
    chunk <- fetch_arrow_chunk(res, n)
    expect_valid_chunk(chunk)
    chunks[[length(chunks) + 1L]] <<- chunk
    list(
      values = as_double_columns(arrow_values(chunk, int64)),
      completed = dbHasCompleted(res),
      rows = dbGetRowCount(res)
    )
  }), warnings)
  expect_equal(actual, expected)
  invisible(chunks)
}

# The values of a time64[us] or timestamp[us] column of `chunk` as strings
# of whole microseconds, NA for NULL: exact also beyond the 2^53 that a
# conversion to seconds would round
arrow_micros <- function(chunk, name) {
  micros <- nanoarrow::convert_array(chunk$children[[name]], bit64::integer64())
  as.character(micros)
}

# All rows of `sql` as one Arrow chunk, checked with expect_valid_chunk(),
# with the result cleared; the chunk must warn with `warnings`
fetch_arrow_all <- function(con, sql, warnings = character()) {
  res <- dbSendQuery(con, sql)
  on.exit(dbClearResult(res))
  chunk <- expect_warnings(fetch_arrow_chunk(res), warnings)
  expect_valid_chunk(chunk)
  chunk
}

# Writes a table `t` with a row for each of `sizes`, numbered by `i`:
# `s` holds text of that many bytes and `b` a blob of that many bytes,
# both NULL for NA
write_sized_table <- function(con, sizes) {
  blobs <- lapply(sizes, function(size) if (!is.na(size)) as.raw(rep(1, size)))
  dbWriteTable(con, "t", data.frame(
    i = seq_along(sizes),
    s = strrep("x", sizes),
    b = blob::as_blob(blobs)
  ))
}

# A result of `sql` whose Arrow chunks hold at most `max_bytes` bytes of text
# or blobs per column instead of 2^31 - 1, so that the tests of the limit
# need little memory; cleared as by local_arrow_result()
local_limited_result <- function(con, sql, max_bytes, envir = parent.frame()) {
  res <- local_arrow_result(con, sql, envir = envir)
  result_set_arrow_max_bytes(res@ptr, max_bytes)
  res
}

# The chunks of at most `n` rows of `res` until it completes,
# each checked with expect_valid_chunk(),
# expecting dbGetRowCount() to count their rows.
# With `quiet = TRUE`, the warnings about the values are muffled.
fetch_arrow_chunks <- function(res, n = -1L, quiet = FALSE) {
  chunks <- list()
  rows <- dbGetRowCount(res)
  while (!dbHasCompleted(res)) {
    chunk <- withCallingHandlers(
      fetch_arrow_chunk(res, n),
      warning = function(w) {
        if (quiet) {
          invokeRestart("muffleWarning")
        }
      }
    )
    expect_valid_chunk(chunk)
    # An empty chunk before the end would never end the loop
    expect_gt(chunk$length, 0)
    if (chunk$length == 0) {
      break
    }
    rows <- rows + chunk$length
    expect_equal(dbGetRowCount(res), rows)
    chunks[[length(chunks) + 1]] <- chunk
  }
  chunks
}

# The numbers of rows of `chunks`
chunk_lengths <- function(chunks) {
  vapply(chunks, function(chunk) chunk$length, numeric(1))
}

# The error of a callback of an Arrow stream as nanoarrow reports it,
# with the code named as in arrow_stream_error_codes(), which differ between systems:
# from the methods of the stream, such as $get_next()
stream_error <- function(code, message) {
  paste0("[", arrow_stream_error_codes()[[code]], "] ", message)
}

# and from nanoarrow::convert_array_stream()
stream_convert_error <- function(code, message) {
  paste0("(", arrow_stream_error_codes()[[code]], "): ", message)
}

# An array of the integer type `schema`, of `size` bytes per value,
# built from its bytes, since nanoarrow converts R vectors to few of them
# without the arrow package.
# `values` are whole numbers that the type holds, NA for null,
# such as the bits of a half float; the bytes are in the native order.
arrow_int_array <- function(values, schema, size) {
  valid <- !is.na(values)
  bytes <- unlist(lapply(values, function(value) {
    bytes <- arrow_int_bytes(if (is.na(value)) 0 else value, size)
    if (.Platform$endian == "big") rev(bytes) else bytes
  }))
  validity <- if (all(valid)) NULL else arrow_validity(valid)
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(
      length = length(values),
      null_count = sum(!valid),
      buffers = list(validity, bytes)
    )
  )
}

# The `size` bytes of the whole number `value`, little-endian,
# in two's complement if negative.
# Eight bytes are made of two halves of four,
# since 2^64 plus a small negative value is beyond double precision.
arrow_int_bytes <- function(value, size) {
  if (size == 8) {
    high <- floor(value / 2^32)
    return(c(
      arrow_int_bytes(value - high * 2^32, 4),
      arrow_int_bytes(high, 4)
    ))
  }
  value <- value %% 2^(8 * size)
  as.raw(floor(value / 256^(seq_len(size) - 1)) %% 256)
}

# An array of the null type of length `n`
arrow_null_array <- function(n) {
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(nanoarrow::na_na()),
    list(length = n, null_count = n)
  )
}

# A struct array of the arrays in `...`, a column per argument, by name
arrow_struct <- function(...) {
  columns <- list(...)
  schema <- nanoarrow::na_struct(
    lapply(columns, nanoarrow::infer_nanoarrow_schema)
  )
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(length = columns[[1]]$length, children = columns)
  )
}

# The validity bitmap of the logical vector `valid`, as a buffer
arrow_validity <- function(valid) {
  nanoarrow::as_nanoarrow_array(valid)$buffers[[2]]
}

# The values of `column`, an array, bound to the placeholder of
# `SELECT $x AS x, typeof($x) AS t` with bind_arrow_stream(), as a data frame
bind_arrow_values <- function(con, column) {
  res <- dbSendQuery(con, "SELECT $x AS x, typeof($x) AS t")
  on.exit(dbClearResult(res))
  bind_arrow_stream(res, arrow_struct(x = column))
  dbFetch(res)
}

# A second result of `sql` on `con`, made as dbSendQuery() does,
# but without clearing the connection's current result, which dbSendQuery() would:
# it stands for a result whose stream reads on while another one is sent.
# Cleared when `envir` exits unless it was cleared before.
local_second_result <- function(con, sql, envir = parent.frame()) {
  res <- new(
    "SQLiteResult",
    sql = sql,
    ptr = result_create(con@ptr, sql, FALSE),
    conn = con,
    bigint = con@bigint
  )
  withr::defer(if (dbIsValid(res)) dbClearResult(res), envir = envir)
  res
}

# A utf8 array of one value of the bytes `bytes`, not validated
arrow_utf8_bytes <- function(bytes) {
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(nanoarrow::na_string()),
    list(
      length = 1,
      null_count = 0,
      buffers = list(NULL, c(0L, length(bytes)), bytes)
    )
  )
}

# Binds `column`, an array, with bind_arrow_stream(),
# and the R vector that nanoarrow converts it to with dbBind(),
# each into a table with a column `x` of the declared type `type`,
# and expects the same storage class and value in every row.
# Returns the rows bound from Arrow, `typeof(x)` as `t` and `x`.
expect_bound_as_dbBind <- function(con, column, type = "") {
  sql <- "SELECT typeof(x) AS t, x FROM %s ORDER BY i"
  for (table in c("arrow_bound", "df_bound")) {
    dbExecute(con, sprintf("CREATE TABLE %s (i INTEGER PRIMARY KEY, x %s)", table, type))
  }
  on.exit({
    dbExecute(con, "DROP TABLE arrow_bound")
    dbExecute(con, "DROP TABLE df_bound")
  })
  n <- column$length

  res <- dbSendStatement(con, "INSERT INTO arrow_bound VALUES ($i, $x)")
  bind_arrow_stream(
    res,
    arrow_struct(i = nanoarrow::as_nanoarrow_array(seq_len(n)), x = column)
  )
  dbClearResult(res)

  res <- dbSendStatement(con, "INSERT INTO df_bound VALUES ($i, $x)")
  dbBind(res, list(i = seq_len(n), x = nanoarrow::convert_array(column)))
  dbClearResult(res)

  arrow_bound <- dbGetQuery(con, sprintf(sql, "arrow_bound"))
  expect_identical(arrow_bound, dbGetQuery(con, sprintf(sql, "df_bound")))
  # Also the exact values, whatever the declared type converts them to in R
  expect_identical(
    dbGetQuery(
      con,
      "SELECT count(*) AS n FROM arrow_bound a JOIN df_bound d USING (i)
       WHERE a.x IS NOT d.x OR typeof(a.x) != typeof(d.x)"
    )$n,
    0L
  )
  arrow_bound
}

# A struct array of the arrays in `...`, a column per argument, by name,
# not validated, for columns that nanoarrow would refuse
arrow_unvalidated_struct <- function(...) {
  columns <- list(...)
  schema <- nanoarrow::na_struct(
    lapply(columns, nanoarrow::infer_nanoarrow_schema)
  )
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(length = columns[[1]]$length, children = columns),
    validate = FALSE
  )
}

# A stream of the struct arrays in `...`, not validated
arrow_unvalidated_stream <- function(...) {
  nanoarrow::basic_array_stream(list(...), validate = FALSE)
}

# An array of the utf8 or binary type `schema` with the offsets `offsets`
# over the bytes `data`, without nulls and not validated:
# 64-bit offsets for large utf8 and large binary, 32-bit ones otherwise,
# in the native byte order
arrow_offsets_array <- function(schema, offsets, data) {
  size <- if (schema$format %in% c("U", "Z")) 8 else 4
  offset_bytes <- function(offset) {
    bytes <- arrow_int_bytes(offset, size)
    if (.Platform$endian == "big") rev(bytes) else bytes
  }
  nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(schema),
    list(
      length = length(offsets) - 1,
      null_count = 0,
      buffers = list(
        NULL,
        unlist(lapply(offsets, offset_bytes)),
        data
      )
    ),
    validate = FALSE
  )
}

# A dictionary array of the indices `indexes` of the integer type `index`,
# of `size` bytes per value, over the array `values`, not validated
arrow_dictionary_array <- function(indexes, values, index, size) {
  schema <- nanoarrow::na_dictionary(
    nanoarrow::infer_nanoarrow_schema(values),
    index
  )
  nanoarrow::nanoarrow_array_modify(
    arrow_int_array(indexes, schema, size),
    list(dictionary = values),
    validate = FALSE
  )
}

# A table `t` with a column `x` without a declared type,
# whose rows hold the SQL literals `values` in this order
write_values_table <- function(con, values) {
  dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, x)")
  dbExecute(con, paste0(
    "INSERT INTO t (x) VALUES ",
    paste0("(", values, ")", collapse = ", ")
  ))
}

# The column `x` of the table of write_values_table() as the array
# of one chunk of the requested Arrow type `type`,
# checked with expect_valid_chunk(); the chunk must warn with `warnings`
fetch_requested <- function(con, type, warnings = character()) {
  res <- dbSendQuery(con, "SELECT x FROM t ORDER BY id")
  on.exit(dbClearResult(res))
  schema <- nanoarrow::na_struct(list(x = type))
  chunk <- expect_warnings(fetch_arrow_chunk(res, schema = schema), warnings)
  expect_valid_chunk(chunk)
  expect_equal(arrow_formats(chunk), c(x = type$format))
  chunk$children$x
}

# The values of `array`, of a 64-bit integer type, as hexadecimal strings
# of their bits, NA for NULL: exact for int64 and uint64,
# which bit64 and nanoarrow can't convert to R exactly
arrow_hex64 <- function(array) {
  bytes <- as.raw(array$buffers[[2]])
  bytes <- matrix(bytes[seq_len(8 * array$length)], nrow = 8)
  hex <- apply(bytes, 2, function(value) {
    if (.Platform$endian == "little") value <- rev(value)
    paste(format(value), collapse = "")
  })
  hex[is.na(suppressWarnings(nanoarrow::convert_array(array, double())))] <- NA
  hex
}

# `x` rounded to the nearest float, as a double
as_float <- function(x) {
  readBin(writeBin(x, raw(), size = 4), "double", n = length(x), size = 4)
}

# Calls `callback` of the Arrow stream `stream` on another thread,
# as arrow's scanner or Acero do, see result_arrow_stream_thread_start(),
# and returns the error code, the message, the schema and the chunks it got
stream_on_thread <- function(stream, callback) {
  result_arrow_stream_thread_start(stream, callback)
  result_arrow_stream_thread_join()
}

# The values of `array`, of a date, time, timestamp or duration type,
# as strings of its whole units, NA for NULL:
# exact also beyond the 2^53 that a conversion to double would round
arrow_units <- function(array) {
  as.character(nanoarrow::convert_array(array, bit64::integer64()))
}
