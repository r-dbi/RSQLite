# Arrow chunks of a result through the internal result_fetch_arrow_chunk(),
# see src/SqliteArrowChunkSink.h.
# Where they agree, chunks are compared with dbFetch() on a separate result.

test_that("integer and NULL columns become int64 and null", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, i, n, m INTEGER)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1, NULL, NULL), (2, -2, NULL, 5)")

  chunks <- expect_same_chunks(con, "SELECT i, n, m FROM t ORDER BY id", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(i = "l", n = "n", m = "l"))
  expect_equal(chunks[[1]]$length, 2L)
  expect_equal(
    arrow_values(chunks[[1]]),
    data.frame(i = c(1, -2), n = NA, m = c(NA, 5))
  )
})

test_that("a chunk is a nanoarrow_array that holds its schema", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS i, NULL AS n")

  chunk <- fetch_arrow_chunk(res)
  expect_s3_class(chunk, "nanoarrow_array", exact = TRUE)
  expect_identical(nanoarrow::as_nanoarrow_array(chunk), chunk)
  expect_output(print(chunk), "<nanoarrow_array struct[1]>", fixed = TRUE)
  schema <- nanoarrow::infer_nanoarrow_schema(chunk)
  expect_s3_class(schema, "nanoarrow_schema", exact = TRUE)
  # Validates the array against the schema
  nanoarrow::nanoarrow_array_set_schema(chunk, schema, validate = TRUE)
  expect_equal(arrow_values(chunk), data.frame(i = 1, n = NA))

  # The schema outlives the array
  rm(chunk)
  gc()
  expect_equal(schema$format, "+s")
})

test_that("64-bit integers keep every digit", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 9007199254740993), (2, -9223372036854775808),",
    "(3, 9223372036854775807), (4, NULL)"
  ))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  chunk <- fetch_arrow_chunk(res)
  expect_equal(
    as.character(arrow_values(chunk, bit64::integer64())$x),
    c("9007199254740993", NA, "9223372036854775807", NA)
  )
  # -2^63 is NA in bit64, and exact as a double,
  # where nanoarrow warns about the other values
  values <- suppressWarnings(arrow_values(chunk))
  expect_equal(values$x[[2]], -2^63)
})

test_that("each chunk types its columns on its own", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, NULL), (2, NULL), (3, 3), (4, NULL)")
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  first <- fetch_arrow_chunk(res, 2)
  expect_equal(arrow_formats(first), c(x = "n"))
  expect_equal(arrow_values(first)$x, c(NA, NA))

  rest <- fetch_arrow_chunk(res, 2)
  expect_equal(arrow_formats(rest), c(x = "l"))
  expect_equal(arrow_values(rest)$x, c(3, NA))
})

test_that("chunks of 1, k and all rows end where dbFetch() ends", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (x INTEGER)")
  dbExecute(con, "INSERT INTO t VALUES (1), (2), (NULL), (4), (5)")
  sql <- "SELECT x FROM t ORDER BY rowid"

  # Each vector gives the chunks of one result, up to past its end:
  # chunks of 1 row, of k rows, of exactly the row count, and of all rows
  for (ns in list(rep(1, 6), c(2, 2, 2), c(5, 1), c(4, 4), c(-1, -1), 6)) {
    expect_same_chunks(con, sql, ns)
  }
})

test_that("a chunk that returns the last row releases the read lock", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  dbWriteTable(con, "t", data.frame(a = 1:3))

  res <- dbSendQuery(con, "SELECT a FROM t")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  expect_equal(fetch_arrow_chunk(res, 2)$length, 2L)
  expect_false(dbHasCompleted(res))
  expect_equal(fetch_arrow_chunk(res, 1)$length, 1L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 3L)

  # The statement is finished and holds no lock on the database
  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)
  expect_equal(dbExecute(con2, "INSERT INTO t VALUES (4)"), 1L)
})

test_that("an empty result gives a chunk of no rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (i INTEGER, x)")

  chunks <- expect_same_chunks(con, "SELECT * FROM t", c(1, -1))
  expect_equal(arrow_formats(chunks[[1]]), c(i = "n", x = "n"))
  expect_equal(chunks[[1]]$length, 0L)

  # A statement without columns gives a struct without children
  res <- local_arrow_result(con, "CREATE TABLE u (a)")
  chunk <- fetch_arrow_chunk(res)
  expect_equal(chunk$length, 0L)
  expect_length(arrow_formats(chunk), 0L)
  expect_true(dbHasCompleted(res))
})

test_that("a step error after the rows of a chunk comes from the next chunk", {
  skip_if_not_installed("nanoarrow")
  # Row 5 fails, so chunks of 1, 2 or 4 rows end right before it
  sql <- "SELECT id, length(json(v)) AS j FROM t1"
  for (n in c(1L, 2L, 4L)) {
    local({
      con <- local_json_error_at_5()
      expected <- dbGetQuery(con, sql, n = 4)
      res <- local_arrow_result(con, sql)

      chunks <- lapply(seq_len(4L / n), function(i) fetch_arrow_chunk(res, n))
      values <- do.call(rbind, lapply(chunks, arrow_values))
      expect_equal(values, expected)
      expect_false(dbHasCompleted(res))
      expect_equal(dbGetRowCount(res), 4L)

      # The error of the read-ahead step, kept for this chunk
      cnd <- expect_error(fetch_arrow_chunk(res, n), "malformed JSON")
      expect_s3_class(cnd, "RSQLite_error")
      expect_false("rows" %in% names(cnd))
      expect_true(dbHasCompleted(res))
      expect_equal(dbGetRowCount(res), 4L)
      expect_equal(fetch_arrow_chunk(res)$length, 0L)
      expect_equal(dbGetRowCount(res), 4L)
    })
  }
})

test_that("a step error among the rows of a chunk ends the fetch", {
  skip_if_not_installed("nanoarrow")
  sql <- "SELECT id, length(json(v)) AS j FROM t1"
  local({
    con <- local_json_error_at_5()
    res <- local_arrow_result(con, sql)
    expect_equal(arrow_values(fetch_arrow_chunk(res, 3))$id, 1:3)

    # The error carries no rows: the fourth row is lost, but counted
    cnd <- expect_error(fetch_arrow_chunk(res, 3), "malformed JSON")
    expect_s3_class(cnd, "RSQLite_error")
    expect_false("rows" %in% names(cnd))
    expect_true(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 4L)
    expect_equal(fetch_arrow_chunk(res, 3)$length, 0L)
  })

  for (n in c(5L, -1L)) {
    local({
      con <- local_json_error_at_5()
      res <- local_arrow_result(con, sql)
      expect_error(fetch_arrow_chunk(res, n), "malformed JSON")
      expect_true(dbHasCompleted(res))
      expect_equal(dbGetRowCount(res), 4L)
      expect_equal(fetch_arrow_chunk(res)$length, 0L)
    })
  }
})

test_that("a handler can't use a result while its Arrow chunk is fetched", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x INTEGER)")

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  res <- NULL
  messages <- character()
  # The busy handler swallows errors, the messages are kept here
  sqliteSetBusyHandler(con2, function(n) {
    messages <<- c(
      tryCatch(dbClearResult(res), error = conditionMessage),
      tryCatch(fetch_arrow_chunk(res, 1), error = conditionMessage),
      tryCatch(dbFetch(res, 1), error = conditionMessage)
    )
    0L
  })

  # The read transaction of `con` holds back the commit of the insert,
  # which the step past the returned row runs, so that it calls the handler
  dbExecute(con, "BEGIN")
  dbGetQuery(con, "SELECT * FROM t")
  res <- dbSendQuery(con2, "INSERT INTO t VALUES (1) RETURNING x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # A statement that writes raises the error of that step at once
  expect_error(fetch_arrow_chunk(res, 1), "locked")
  expect_match(
    messages[[1]],
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  for (message in messages[2:3]) {
    expect_match(
      message,
      "Can't fetch from or bind to a result, or read its column info, while one of its fetches or binds is running"
    )
  }
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
  dbExecute(con, "COMMIT")
})

test_that("real, text and blob values fail the chunk and complete the result", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, NULL), (3, 'three')")

  values <- c("SELECT 1.5 AS x", "SELECT 'a' AS x", "SELECT x'00' AS x")
  types <- c("real", "text", "blob")
  for (i in seq_along(values)) {
    res <- local_arrow_result(con, values[[i]])
    expect_error(
      fetch_arrow_chunk(res),
      paste0("Column `x`: Arrow arrays of ", types[[i]], " values are not supported yet."),
      fixed = TRUE
    )
    expect_true(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 0L)
    expect_equal(fetch_arrow_chunk(res)$length, 0L)
    dbClearResult(res)
  }

  # Also after integers and NULL, in a later chunk
  res <- local_arrow_result(con, "SELECT id, x FROM t ORDER BY id")
  expect_equal(fetch_arrow_chunk(res, 1)$length, 1L)
  expect_error(
    fetch_arrow_chunk(res, 2),
    "Column `x`: Arrow arrays of text values",
    fixed = TRUE
  )
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("an Arrow chunk needs a bound query and a valid number of rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT ? AS x")
  expect_error(fetch_arrow_chunk(res), "needs to be bound")

  dbBind(res, list(1L))
  for (n in list(0L, -2L, NA_integer_)) {
    expect_error(fetch_arrow_chunk(res, n), "`n` must be positive, or -1")
  }
  expect_false(dbHasCompleted(res))
  expect_equal(arrow_values(fetch_arrow_chunk(res, 1))$x, 1)
  expect_true(dbHasCompleted(res))

  # A cleared result
  dbClearResult(res)
  expect_error(fetch_arrow_chunk(res), "Invalid result set")
})

test_that("a result fetched as Arrow arrays can't be fetched as a data frame", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT ? AS x")
  # Fetches that fail before reading rows don't claim the result
  expect_error(dbFetch(res), "needs to be bound")
  dbBind(res, list(1:3))
  # A fetch of no rows reads no row, and doesn't claim the result
  expect_equal(dbFetch(res, 0), data.frame(x = integer()))
  expect_equal(arrow_values(fetch_arrow_chunk(res, 1))$x, 1)

  expect_error(dbFetch(res), class = "RSQLite_error_fetch_kind")
  expect_snapshot(dbFetch(res), error = TRUE)
  # Neither do the column info or the state of the result,
  # and the refused fetch leaves the result as it was
  expect_equal(dbFetch(res, 0), data.frame(x = integer()))
  expect_equal(dbColumnInfo(res)$type, "integer")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
  expect_equal(dbGetRowsAffected(res), 0L)
  expect_equal(arrow_values(fetch_arrow_chunk(res))$x, c(2, 3))

  # A new execution keeps the claim
  dbBind(res, list(4L))
  expect_error(dbFetch(res, 1), class = "RSQLite_error_fetch_kind")
  expect_equal(arrow_values(fetch_arrow_chunk(res))$x, 4)
})

test_that("a result fetched as a data frame can't be fetched as Arrow arrays", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT ? AS x")
  # Fetches that fail before reading rows don't claim the result
  expect_error(fetch_arrow_chunk(res), "needs to be bound")
  dbBind(res, list(1:3))
  expect_error(fetch_arrow_chunk(res, 0L), "`n` must be positive")
  expect_equal(dbFetch(res, 1)$x, 1L)

  expect_error(fetch_arrow_chunk(res), class = "RSQLite_error_fetch_kind")
  expect_snapshot(fetch_arrow_chunk(res), error = TRUE)
  # The refused fetch leaves the result as it was
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
  expect_equal(dbFetch(res)$x, 2:3)

  # A new execution keeps the claim
  dbBind(res, list(4L))
  expect_error(fetch_arrow_chunk(res), class = "RSQLite_error_fetch_kind")
  expect_equal(dbFetch(res)$x, 4L)
})

test_that("a data-frame fetch claims the result also if its warning fails", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "CREATE TABLE t (x)")
  withr::local_options(warn = 2)
  expect_error(dbFetch(res), "should only be used with `SELECT`")
  # The user asked for a data frame
  expect_error(fetch_arrow_chunk(res), class = "RSQLite_error_fetch_kind")
})
