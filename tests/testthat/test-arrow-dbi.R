# RSQLite's methods for DBI's Arrow generics, see ?"SQLiteResultArrow-class"

test_that("Arrow methods read the columns in their Arrow types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con(extended_types = TRUE)
  dbExecute(con, "CREATE TABLE t (i INTEGER, r REAL, t TEXT, b BLOB, d DATE, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1.5, 'a', x'0102', '2020-01-02', NULL)")
  dbExecute(con, "INSERT INTO t VALUES (NULL, NULL, NULL, NULL, NULL, NULL)")

  stream <- dbGetQueryArrow(con, "SELECT * FROM t")
  expect_s3_class(stream, "nanoarrow_array_stream")
  schema <- stream$get_schema()
  expect_identical(
    schema_formats(schema),
    c(i = "i", r = "g", t = "u", b = "z", d = "tdD", x = "n")
  )
  out <- as.data.frame(stream)
  expect_identical(out$i, c(1L, NA))
  expect_identical(out$r, c(1.5, NA))
  expect_identical(out$t, c("a", NA))
  expect_identical(out$d, as.Date(c("2020-01-02", NA)))

  res <- dbSendQueryArrow(con, "SELECT * FROM t")
  expect_s4_class(res, "SQLiteResultArrow")
  expect_s4_class(res, "DBIResultArrow")
  chunk <- dbFetchArrowChunk(res)
  expect_s3_class(chunk, "nanoarrow_array")
  expect_identical(arrow_formats(chunk), schema_formats(schema))
  expect_identical(as.data.frame(chunk), out)
  dbClearResult(res)
})

test_that("dbFetchArrowChunk() fetches 65536 rows, then a chunk of zero rows of the same types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 70000)",
    "SELECT x, x / 2.0 AS y FROM s"
  )
  res <- dbSendQueryArrow(con, sql)
  withr::defer(dbClearResult(res))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0)

  chunk <- dbFetchArrowChunk(res)
  expect_identical(chunk$length, 65536L)
  expect_identical(arrow_formats(chunk), c(x = "i", y = "g"))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 65536)

  chunk <- dbFetchArrowChunk(res)
  expect_identical(chunk$length, 70000L - 65536L)
  expect_identical(as.data.frame(chunk)$x[[1]], 65537L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 70000)

  chunk <- dbFetchArrowChunk(res)
  expect_identical(chunk$length, 0L)
  expect_identical(arrow_formats(chunk), c(x = "i", y = "g"))
  expect_true(dbHasCompleted(res))
})

test_that("dbFetchArrow() returns a lazy stream over the remaining rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 140000)",
    "SELECT x FROM s"
  )
  res <- dbSendQueryArrow(con, sql)
  withr::defer(dbClearResult(res))
  expect_identical(dbFetchArrowChunk(res)$length, 65536L)

  stream <- dbFetchArrow(res)
  # Nothing read yet
  expect_equal(dbGetRowCount(res), 65536)
  # The schema reads the next chunk, which counts once it is handed out
  expect_identical(schema_formats(stream$get_schema()), c(x = "i"))
  expect_equal(dbGetRowCount(res), 65536)
  expect_false(dbHasCompleted(res))

  chunk <- stream$get_next()
  expect_identical(chunk$length, 65536L)
  expect_identical(as.data.frame(chunk)$x[[1]], 65537L)
  expect_equal(dbGetRowCount(res), 131072)
  expect_false(dbHasCompleted(res))

  expect_identical(stream$get_next()$length, 140000L - 131072L)
  expect_null(stream$get_next())
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 140000)

  # A later stream has the types and no rows
  stream <- dbFetchArrow(res)
  expect_identical(schema_formats(stream$get_schema()), c(x = "i"))
  expect_null(stream$get_next())
})

test_that("dbSendQueryArrow() and dbGetQueryArrow() bind lists, data frames and Arrow streams", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT ? + 1 AS a, ? AS b"

  expected <- data.frame(a = c(2L, 3L), b = c("x", "y"))
  params <- list(1:2, c("x", "y"))
  expect_identical(as.data.frame(dbGetQueryArrow(con, sql, params = params)), expected)
  df <- data.frame(p = 1:2, q = c("x", "y"))
  expect_identical(
    as.data.frame(dbGetQueryArrow(con, sql, params = unname(df))),
    expected
  )
  stream <- nanoarrow::as_nanoarrow_array_stream(
    data.frame(p = 1:2, q = c("x", "y"))
  )
  expect_error(
    dbGetQueryArrow(con, sql, params = stream),
    "Cannot use named parameters for anonymous/numbered placeholders"
  )
  stream <- nanoarrow::as_nanoarrow_array_stream(
    structure(data.frame(1:2, c("x", "y")), names = c("", ""))
  )
  expect_identical(as.data.frame(dbGetQueryArrow(con, sql, params = stream)), expected)

  # By name, from an Arrow stream, also with dbBindArrow() and dbBind() later
  res <- dbSendQueryArrow(
    con,
    "SELECT :p + 1 AS a, :q AS b",
    params = nanoarrow::as_nanoarrow_array_stream(df)
  )
  withr::defer(dbClearResult(res))
  expect_identical(as.data.frame(dbFetchArrow(res)), expected)
  expect_identical(
    withVisible(dbBindArrow(res, nanoarrow::as_nanoarrow_array_stream(df[2:1, ]))),
    list(value = res, visible = FALSE)
  )
  expect_identical(as.data.frame(dbFetchArrowChunk(res)), expected[2:1, ], ignore_attr = TRUE)
  dbBind(res, list(p = 5L, q = "z"))
  expect_identical(as.data.frame(dbFetchArrowChunk(res)), data.frame(a = 6L, b = "z"))
})

test_that("dbBindArrow() binds an Arrow stream to a result of dbSendQuery()", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT ? AS a")
  stream <- nanoarrow::as_nanoarrow_array_stream(
    structure(data.frame(c(2^40, NA)), names = "")
  )
  expect_identical(withVisible(dbBindArrow(res, stream))$visible, FALSE)
  expect_identical(dbFetch(res), data.frame(a = c(2^40, NA)))
})

test_that("a failed bind leaves no open result", {
  skip_if_not_installed("nanoarrow")
  con <- dbConnect(SQLite())
  expect_error(dbSendQueryArrow(con, "SELECT ? AS a", params = list(1, 2)))
  expect_error(dbGetQueryArrow(con, "SELECT :a AS a", params = list(b = 1)))
  stream <- nanoarrow::as_nanoarrow_array_stream(data.frame(b = 1))
  expect_error(dbGetQueryArrow(con, "SELECT :a AS a", params = stream))
  expect_error(dbGetQueryArrow(con, "SELLECT 1"), class = "RSQLite_error")
  # No warning about a result to close
  expect_no_warning(res <- dbSendQueryArrow(con, "SELECT 1 AS a"))
  dbClearResult(res)
  expect_no_warning(dbDisconnect(con))
})

test_that("Arrow fetches warn about the values that the types change", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT 1 AS x UNION ALL SELECT 'a'"
  warning <- "Column `x`: 1 value of type text converted to int32"

  res <- dbSendQueryArrow(con, sql)
  chunk <- expect_warnings(dbFetchArrowChunk(res), warning)
  expect_identical(as.data.frame(chunk)$x, c(1L, 0L))
  dbClearResult(res)

  out <- expect_warnings(as.data.frame(dbGetQueryArrow(con, sql)), warning)
  expect_identical(out$x, c(1L, 0L))
})

test_that("an error in the middle of the rows fails the stream for good", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 70000)",
    "SELECT x, json(CASE WHEN x = 70000 THEN 'oops' ELSE '1' END) AS j FROM s"
  )

  stream <- dbGetQueryArrow(con, sql)
  expect_identical(stream$get_next()$length, 65536L)
  expect_error(stream$get_next(), stream_error("EIO", "malformed JSON"), fixed = TRUE)
  expect_error(stream$get_next(), stream_error("EIO", "malformed JSON"), fixed = TRUE)
  expect_error(as.data.frame(dbGetQueryArrow(con, sql)), "malformed JSON")

  # dbFetchArrowChunk() raises it as an RSQLite_error
  res <- dbSendQueryArrow(con, sql)
  withr::defer(dbClearResult(res))
  expect_identical(dbFetchArrowChunk(res)$length, 65536L)
  cnd <- expect_error(dbFetchArrowChunk(res), class = "RSQLite_error")
  expect_match(conditionMessage(cnd), "malformed JSON")
  expect_identical(conditionCall(cnd), quote(dbFetchArrowChunk(res)))
  expect_false(dbHasCompleted(res))
  expect_error(dbFetchArrowChunk(res), class = "RSQLite_error")
})

test_that("clearing a result ends its stream, disconnecting doesn't", {
  skip_if_not_installed("nanoarrow")
  con <- dbConnect(SQLite())
  sql <- "SELECT 1 AS x UNION ALL SELECT 2"

  res <- dbSendQueryArrow(con, sql)
  stream <- dbFetchArrow(res)
  dbClearResult(res)
  expect_false(dbIsValid(res))
  expect_error(
    as.data.frame(stream),
    "Can't read an Arrow stream after its result has been cleared."
  )
  expect_error(dbFetchArrow(res), "Invalid result set")
  expect_error(dbFetchArrowChunk(res), "Invalid result set")

  # An uncleared result is in use for dbDisconnect(), and the stream reads on
  res <- dbSendQueryArrow(con, sql)
  stream <- dbFetchArrow(res)
  expect_warning(dbDisconnect(con), "There are 1 result in use")
  expect_identical(as.data.frame(stream)$x, 1:2)
})

test_that("dbGetQueryArrow() hands its result over to the stream", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  dbWriteTable(con, "t", data.frame(x = 1:70000))
  sql <- "SELECT x FROM t"

  # Other queries on the connection don't close it
  stream <- dbGetQueryArrow(con, sql)
  expect_no_warning(expect_identical(dbGetQuery(con, "SELECT 2 AS y")$y, 2L))
  expect_no_warning(res <- dbSendQueryArrow(con, "SELECT 3 AS z"))
  expect_identical(as.data.frame(dbFetchArrow(res))$z, 3L)
  dbClearResult(res)
  expect_identical(nrow(as.data.frame(stream)), 70000L)

  # Until the stream has ended, its statement keeps its read lock
  stream <- dbGetQueryArrow(con, sql)
  expect_identical(stream$get_next()$length, 65536L)
  expect_error(dbExecute(con, "DROP TABLE t"), "locked")
  expect_identical(stream$get_next()$length, 70000L - 65536L)
  expect_null(stream$get_next())
  dbExecute(con, "CREATE TABLE u AS SELECT * FROM t")
  expect_silent(dbExecute(con, "DROP TABLE t"))

  # Also until it is released, or collected by R
  stream <- dbGetQueryArrow(con, "SELECT x FROM u")
  expect_identical(stream$get_next()$length, 65536L)
  expect_error(dbExecute(con, "DROP TABLE u"), "locked")
  stream$release()
  dbExecute(con, "CREATE TABLE t AS SELECT * FROM u")
  expect_silent(dbExecute(con, "DROP TABLE u"))

  stream <- dbGetQueryArrow(con, "SELECT x FROM t")
  expect_identical(stream$get_next()$length, 65536L)
  rm(stream)
  gc()
  expect_silent(dbExecute(con, "DROP TABLE t"))

  # dbDisconnect() doesn't warn and leaves the database open for the stream
  dbWriteTable(con, "t", data.frame(x = 1:3))
  stream <- dbGetQueryArrow(con, sql)
  expect_silent(dbDisconnect(con))
  expect_identical(as.data.frame(stream)$x, 1:3)
})

test_that("a stream of dbGetQueryArrow() reads on another thread", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 70000)",
    "SELECT x FROM s"
  )
  stream <- dbGetQueryArrow(con, sql)
  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, 0L)
  expect_identical(schema_formats(out$schema), c(x = "i"))
  expect_identical(vapply(out$chunks, function(x) x$length, integer(1)), c(65536L, 70000L - 65536L))
  stream$release()
})

test_that("a result of dbSendQueryArrow() is fetched as Arrow arrays only", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT 1 AS x UNION ALL SELECT 2"

  # Also before an Arrow fetch
  res <- dbSendQueryArrow(con, sql)
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  expect_error(dbFetch(res@result), class = "RSQLite_error_fetch_kind")
  expect_snapshot(dbFetch(res@result), error = TRUE)
  # DBI's method converts the whole stream
  expect_identical(dbFetch(res), data.frame(x = 1:2))
  expect_true(dbHasCompleted(res))
  expect_error(dbFetch(res@result, n = 1), class = "RSQLite_error_fetch_kind")
  dbClearResult(res)

  # An unbound result can't be fetched
  res <- dbSendQueryArrow(con, "SELECT ? AS x")
  expect_error(dbFetchArrow(res), "Query needs to be bound before fetching")
  expect_error(dbFetchArrowChunk(res), "Query needs to be bound before fetching")
  dbBind(res, list(1))
  expect_error(dbFetch(res@result), class = "RSQLite_error_fetch_kind")
  expect_identical(as.data.frame(dbFetchArrowChunk(res)), data.frame(x = 1))
})

test_that("a new query closes an open result of dbSendQueryArrow()", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- dbSendQueryArrow(con, "SELECT 1 AS x")
  expect_true(dbIsValid(res))
  expect_warning(res2 <- dbSendQueryArrow(con, "SELECT 2 AS x"), "Closing open result set")
  expect_false(dbIsValid(res))
  expect_identical(as.data.frame(dbFetchArrow(res2))$x, 2L)
  dbClearResult(res2)
  expect_warning(dbClearResult(res2), "Expired")
})

test_that("integers are int32 when the first chunk fits, as for dbFetch()", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (i INTEGER, n INTEGER)")
  dbExecute(con, "INSERT INTO t VALUES (2147483647, NULL), (-2147483648, NULL), (NULL, NULL)")

  stream <- dbGetQueryArrow(con, "SELECT i, n, NULL AS e, i + 0.5 AS r FROM t")
  # A column of only NULL takes int32 from its declared type, as for dbFetch()
  expect_identical(
    schema_formats(stream$get_schema()),
    c(i = "i", n = "i", e = "n", r = "g")
  )
  out <- as.data.frame(stream)
  # -2^31 is NA in R, also for dbFetch()
  expect_identical(out$i, c(2147483647L, NA, NA))
  expect_identical(
    out[c("i", "n", "r")],
    dbGetQuery(con, "SELECT i, n, i + 0.5 AS r FROM t")
  )

  # A real later in the first chunk widens the column to double, as before
  stream <- dbGetQueryArrow(con, "SELECT 1 AS x UNION ALL SELECT 2.5")
  expect_identical(as.data.frame(stream)$x, c(1, 2.5))
})

test_that("integers beyond 32 bits in the first chunk follow `bigint`", {
  skip_if_not_installed("nanoarrow")
  sql <- "SELECT 1 AS x UNION ALL SELECT 2147483648 UNION ALL SELECT NULL ORDER BY 1"

  # The default, "integer64"
  con <- local_arrow_con()
  stream <- dbGetQueryArrow(con, sql)
  expect_identical(schema_formats(stream$get_schema()), c(x = "l"))
  expect_identical(
    as.character(
      nanoarrow::convert_array_stream(stream, data.frame(x = bit64::integer64()))$x
    ),
    c(NA, "1", "2147483648")
  )
  expect_identical(class(dbGetQuery(con, sql)$x), "integer64")

  con <- local_arrow_con(bigint = "integer")
  chunk <- expect_warnings(
    fetch_first_arrow_chunk(con, sql),
    "Column `x`: 1 value of type integer out of the range of int32, NULL is returned"
  )
  expect_identical(arrow_formats(chunk), c(x = "i"))
  expect_identical(as.data.frame(chunk)$x, c(NA, 1L, NA))

  con <- local_arrow_con(bigint = "numeric")
  chunk <- fetch_first_arrow_chunk(con, sql)
  expect_identical(arrow_formats(chunk), c(x = "g"))
  expect_identical(as.data.frame(chunk)$x, c(NA, 1, 2147483648))

  con <- local_arrow_con(bigint = "character")
  chunk <- fetch_first_arrow_chunk(con, sql)
  expect_identical(arrow_formats(chunk), c(x = "u"))
  expect_identical(as.data.frame(chunk)$x, c(NA, "1", "2147483648"))
  expect_identical(as.data.frame(chunk)$x, dbGetQuery(con, sql)$x)
})

test_that("an int32 column takes an integer beyond 32 bits in a later chunk as NULL", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con(bigint = "character")
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 65537)",
    "SELECT CASE WHEN x = 65537 THEN 2147483648 ELSE x END AS x FROM s"
  )
  res <- local_arrow_query(con, sql)
  chunk <- expect_warnings(dbFetchArrowChunk(res))
  expect_identical(arrow_formats(chunk), c(x = "i"))
  chunk <- expect_warnings(
    dbFetchArrowChunk(res),
    "Column `x`: 1 value of type integer out of the range of int32, NULL is returned"
  )
  expect_identical(arrow_formats(chunk), c(x = "i"))
  expect_identical(as.data.frame(chunk)$x, NA_integer_)
  dbClearResult(res)

  # Also through the stream
  stream <- dbGetQueryArrow(con, sql)
  out <- expect_warnings(
    as.data.frame(stream),
    "Column `x`: 1 value of type integer out of the range of int32, NULL is returned"
  )
  expect_identical(out$x, c(1:65536, NA))
})

test_that("the internal Arrow fetches keep int64 for integers", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS x")
  expect_identical(arrow_formats(fetch_arrow_chunk(res)), c(x = "l"))
})

test_that("later chunks keep int32 where DBI's default methods kept the values", {
  skip_if_not_installed("nanoarrow")
  # A change from DBI's default methods, which converted the data frames
  # of dbFetch(): a decision of this default, see ?"SQLiteResultArrow-class"
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 65538)",
    "SELECT CASE x WHEN 65537 THEN 3000000000 WHEN 65538 THEN 2.5 ELSE x END AS x FROM s"
  )
  out <- expect_warnings(
    as.data.frame(dbGetQueryArrow(con, sql)),
    c(
      "Column `x`: 1 value of type real truncated to int32",
      "Column `x`: 1 value of type integer out of the range of int32, NULL is returned"
    )
  )
  expect_identical(tail(out$x, 2), c(NA, 2L))
})

test_that("warnings of a dbGetQueryArrow() stream read on another thread reach R", {
  skip_if_not_installed("nanoarrow")
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 70000)",
    "SELECT CASE WHEN x = 70000 THEN 3000000000 ELSE x END AS id FROM s"
  )
  warning <- "Column `id`: 1 value of type integer out of the range of int32, NULL is returned"

  # When R's main thread releases the stream,
  # also after the garbage collector and another stream's call have dropped
  # the shares that streams dropped on another thread
  con <- local_arrow_con()
  con2 <- local_arrow_con()
  for (drain in c(FALSE, TRUE)) {
    stream <- dbGetQueryArrow(con, sql)
    out <- expect_warnings(stream_on_thread(stream, "read"))
    expect_identical(out$code, 0L)
    expect_identical(tail(as.data.frame(out$chunks[[2]])$id, 1), NA_integer_)
    if (drain) {
      gc()
      expect_identical(as.data.frame(dbGetQueryArrow(con2, "SELECT 1 AS x"))$x, 1L)
    }
    expect_warnings(stream$release(), warning)
    expect_warnings(dbExecute(con, "SELECT 1"))
  }

  # Before the next query on the connection
  stream <- dbGetQueryArrow(con, sql)
  expect_warnings(stream_on_thread(stream, "read"))
  expect_warnings(dbExecute(con, "SELECT 1"), warning)
  expect_warnings(stream$release())

  # Before R's next call on another result of the connection
  stream <- dbGetQueryArrow(con, sql)
  res <- local_arrow_query(con, "SELECT 1 AS x")
  expect_warnings(stream_on_thread(stream, "read"))
  expect_warnings(dbHasCompleted(res), warning)
  expect_warnings(stream$release())
  dbClearResult(res)

  # In dbDisconnect(), after closing the connection
  con <- dbConnect(SQLite())
  stream <- dbGetQueryArrow(con, sql)
  expect_warnings(stream_on_thread(stream, "read"))
  expect_error(
    withr::with_options(list(warn = 2), dbDisconnect(con)),
    "out of the range of int32"
  )
  expect_false(dbIsValid(con))
  expect_warnings(stream$release())

  # When R's main thread releases the stream after dbDisconnect()
  con <- dbConnect(SQLite())
  stream <- dbGetQueryArrow(con, sql)
  dbDisconnect(con)
  expect_warnings(stream_on_thread(stream, "read"))
  rm(con)
  gc()
  expect_warnings(stream$release(), warning)
})

test_that("a queued warning made an error fails the next query before it runs", {
  skip_if_not_installed("nanoarrow")
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 70000)",
    "SELECT CASE WHEN x = 70000 THEN 3000000000 ELSE x END AS id FROM s"
  )
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a)")
  stream <- dbGetQueryArrow(con, sql)
  expect_warnings(stream_on_thread(stream, "read"))
  expect_error(
    withr::with_options(list(warn = 2), dbExecute(con, "INSERT INTO t VALUES (1)")),
    "out of the range of int32"
  )
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
  expect_identical(dbExecute(con, "INSERT INTO t VALUES (1)"), 1L)
  expect_warnings(stream$release())
})

test_that("the DBI methods for results work on an SQLiteResultArrow", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT 1 AS x, 'a' AS y"
  res <- dbSendQueryArrow(con, sql)
  expect_identical(
    dbColumnInfo(res),
    data.frame(name = c("x", "y"), type = c("integer", "character"))
  )
  expect_identical(dbGetStatement(res), sql)
  expect_equal(dbGetRowCount(res), 0)
  expect_equal(dbGetRowsAffected(res), 0)
  expect_false(dbHasCompleted(res))
  expect_snapshot(res)
  dbFetchArrowChunk(res)
  expect_equal(dbGetRowCount(res), 1)
  expect_true(dbHasCompleted(res))
  expect_true(dbIsValid(res))
  expect_true(dbClearResult(res))
  expect_false(dbIsValid(res))
  expect_snapshot(res)
})

test_that("bigint = 'character' names the reading of text as int64", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con(bigint = "character")
  sql <- "SELECT 4294967296 AS x UNION ALL SELECT 'abc'"
  chunk <- expect_warnings(
    fetch_first_arrow_chunk(con, sql),
    "Column `x`: 1 value of type text converted to int64"
  )
  expect_identical(as.data.frame(chunk)$x, c("4294967296", "0"))
})

test_that("dbColumnInfo() gives the types of the Arrow methods", {
  skip_if_not_installed("nanoarrow")
  sql <- paste(
    "SELECT 1 AS i, 3000000000 AS b, 1.5 AS r, 'a' AS s, x'01' AS z,",
    "CAST(NULL AS INTEGER) AS ni, NULL AS n"
  )
  types <- function(con) {
    res <- local_arrow_query(con, sql, envir = parent.frame())
    info <- dbColumnInfo(res)
    # bigint = "integer" warns about the integer beyond 32 bits
    df <- suppressWarnings(as.data.frame(dbFetchArrow(res)))
    expect_identical(info$name, names(df))
    expect_identical(info$type, unname(vapply(df, arrow_column_type, character(1))))
    stats::setNames(info$type, info$name)
  }
  expect_identical(
    types(local_arrow_con()),
    c(i = "integer", b = "double", r = "double", s = "character", z = "blob", ni = "logical", n = "logical")
  )
  expect_identical(types(local_arrow_con(bigint = "integer"))[["b"]], "integer")
  expect_identical(types(local_arrow_con(bigint = "character"))[["b"]], "character")

  # Without losing the first chunk
  con <- local_arrow_con()
  res <- local_arrow_query(con, "SELECT 1 AS x UNION ALL SELECT 2")
  dbColumnInfo(res)
  expect_identical(as.data.frame(dbFetchArrowChunk(res))$x, 1:2)
})

test_that("show() raises nothing while another thread reads", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_query(
    con,
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 10) SELECT x FROM s"
  )
  stream <- dbFetchArrow(res)
  result_set_pause_after_rows(res@result@ptr, 5)
  result_arrow_stream_thread_start(stream, "read")
  expect_true(result_arrow_stream_thread_wait())
  expect_snapshot(res)
  result_arrow_stream_thread_resume()
  result_arrow_stream_thread_join()
  stream$release()
})
