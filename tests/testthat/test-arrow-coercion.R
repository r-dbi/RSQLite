# The warnings about the values that the types of the columns of an Arrow chunk
# change, see src/SqliteArrowColumn.h and R/warn-coercion.R.
# The other test-arrow-*.R files expect them where their values change.

test_that("integers that a double doesn't hold exactly are reported", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 9007199254740992), (2, 9007199254740993),",
    "(3, -9007199254740993), (4, -9223372036854775808),",
    "(5, 9223372036854775807), (6, 9223372036854774784), (7, 0.5)"
  ))
  sql <- "SELECT x FROM t ORDER BY id"
  rounded <- function(n) {
    paste0(
      "Column `x`: ", n, " values of type integer rounded to the nearest double"
    )
  }

  # When a real widens an int64 column: 2^53, -2^63, and the largest double
  # below 2^63 are exact
  chunk <- fetch_arrow_all(con, sql, rounded(3))
  expect_equal(arrow_formats(chunk), c(x = "g"))

  # When the integers come after a real in a double column,
  # in the first chunk or in a later one
  sql <- "SELECT x FROM t ORDER BY id = 7 DESC, id"
  chunk <- fetch_arrow_all(con, sql, rounded(3))
  expect_equal(arrow_formats(chunk), c(x = "g"))
  res <- local_arrow_result(con, sql)
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(x = "g"))
  expect_warnings(fetch_arrow_chunk(res), rounded(3))
})

test_that("text whose integer a double doesn't hold is converted, not rounded", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()

  # As CAST(x AS REAL) reads the text, in the first chunk
  chunk <- fetch_arrow_all(
    con,
    paste(
      "SELECT column1 AS x FROM (VALUES (1), ('9007199254740993'),",
      "(9007199254740993), (0.5))"
    ),
    c(
      "Column `x`: 1 value of type text converted to double",
      "Column `x`: 1 value of type integer rounded to the nearest double"
    )
  )
  expect_identical(arrow_values(chunk)$x, c(1, 2^53, 2^53, 0.5))
})

test_that("text saturating int64 reads as double when a real widens the column", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()

  # The reading of the text as an integer saturates to INT64_MIN,
  # which a double holds exactly and which equals the reading as a real:
  # only the saturation keeps the row for the widening,
  # which turns the NULL of the int64 column into that real
  chunk <- fetch_arrow_all(
    con,
    "SELECT column1 AS x FROM (VALUES (1), ('-9223372036854775809'), (0.5))",
    "Column `x`: 1 value of type text converted to double"
  )
  expect_identical(arrow_values(chunk)$x, c(1, -2^63, 0.5))
  expect_identical(chunk$children$x$null_count, 0L)
})

test_that("one warning per column and kind, whatever the number of values", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM r",
    "WHERE i < 100001)",
    "SELECT CAST(i AS TEXT) AS x, iif(i = 1, 1, 'abc') AS y,",
    "iif(i = 1, 'a', i) AS z FROM r"
  )

  # In the first chunk and in a later one; counts print in full
  warnings <- c(
    "Column `y`: 100000 values of type text converted to int64",
    "Column `z`: 100000 values of type integer converted to utf8"
  )
  fetch_arrow_all(con, sql, warnings)
  res <- local_arrow_result(con, sql)
  expect_warnings(fetch_arrow_chunk(res, 1), character())
  expect_warnings(fetch_arrow_chunk(res), warnings)
})

test_that("the warnings are plain warnings without a call, like dbFetch()'s", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'))"

  res <- local_arrow_result(con, sql)
  arrow <- expect_warning(fetch_arrow_chunk(res))
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  data_frame <- expect_warning(dbFetch(res), "mixed type")

  expect_identical(class(arrow), class(data_frame))
  expect_null(conditionCall(arrow))
  expect_identical(
    conditionMessage(arrow),
    "Column `x`: 1 value of type text converted to int64"
  )
})

test_that("a warning made an error leaves the result usable", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 4)")
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  # The chunk is complete before the warning, and lost with the error:
  # its rows count as fetched
  withr::local_options(warn = 2)
  expect_error(
    fetch_arrow_chunk(res, 2),
    "Column `x`: 1 value of type text converted to int64",
    fixed = TRUE
  )
  expect_true(dbIsValid(res))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)

  chunk <- fetch_arrow_chunk(res)
  expect_valid_chunk(chunk)
  expect_identical(arrow_values(chunk)$x, c(3, 4))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
  dbClearResult(res)
  expect_false(dbIsValid(res))
})

test_that("a handler of the warning can clear the result or fetch from it", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'd')")
  sql <- "SELECT x FROM t ORDER BY id"

  # The fetch has returned, the result isn't busy,
  # and the chunk owns its values
  res <- local_arrow_result(con, sql)
  chunk <- withCallingHandlers(
    fetch_arrow_chunk(res, 2),
    warning = function(w) {
      dbClearResult(res)
      invokeRestart("muffleWarning")
    }
  )
  expect_false(dbIsValid(res))
  expect_valid_chunk(chunk)
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_error(fetch_arrow_chunk(res), "Invalid result set")

  res <- local_arrow_result(con, sql)
  inner <- NULL
  chunk <- withCallingHandlers(
    fetch_arrow_chunk(res, 2),
    warning = function(w) {
      if (is.null(inner)) {
        inner <<- fetch_arrow_chunk(res, 1)
      }
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_identical(arrow_values(inner)$x, 3)
  expect_equal(dbGetRowCount(res), 3L)
  expect_warnings(
    chunk <- fetch_arrow_chunk(res),
    "Column `x`: 1 value of type text converted to int64"
  )
  expect_identical(arrow_values(chunk)$x, 0)
  expect_true(dbHasCompleted(res))
  dbClearResult(res)

  # A handler that exits loses the chunk, and the next fetch goes on
  res <- local_arrow_result(con, sql)
  expect_identical(
    tryCatch(fetch_arrow_chunk(res, 2), warning = function(w) "exited"),
    "exited"
  )
  expect_equal(dbGetRowCount(res), 2L)
  expect_warnings(
    chunk <- fetch_arrow_chunk(res),
    "Column `x`: 1 value of type text converted to int64"
  )
  expect_identical(arrow_values(chunk)$x, c(3, 0))
})

test_that("a chunk that fails raises no warnings about its values", {
  skip_if_not_installed("nanoarrow")
  con <- local_json_error_at_5()
  res <- local_arrow_result(
    con,
    "SELECT iif(id = 2, 'a', id) AS x, length(json(v)) AS j FROM t1"
  )

  # The text in row 2 would be reported
  expect_warnings(
    expect_error(fetch_arrow_chunk(res), "malformed JSON"),
    character()
  )
  expect_true(dbHasCompleted(res))
})
