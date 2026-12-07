# An Arrow chunk whose warnings don't return, because one is made an error,
# a handler exits, or building them fails, is kept for the next fetch,
# see fetch_arrow_chunk_warn() and SqliteResultImpl::fetch_arrow_chunk().

test_that("a chunk whose warning is made an error comes with the next fetch", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 4)")
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  withr::local_options(warn = 2)

  expect_error(
    fetch_arrow_chunk(res, 2),
    "Column `x`: 1 value of type text converted to int64",
    fixed = TRUE
  )
  expect_true(dbIsValid(res))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)

  # Whole, whatever `n`, and without warning again
  chunk <- expect_warnings(fetch_arrow_chunk(res, 1))
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)

  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(3, 4))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("a kept chunk is a valid Arrow array", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT column1 AS x FROM (VALUES (1), ('a'))")

  expect_identical(
    tryCatch(fetch_arrow_chunk(res), warning = function(w) "exited"),
    "exited"
  )
  expect_valid_chunk(fetch_arrow_chunk(res))
})

test_that("a chunk of all rows is kept until it is handed out", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT column1 AS x FROM (VALUES (1), ('a'))")
  withr::local_options(warn = 2)

  # The statement is done, but the rows haven't reached the caller
  expect_error(fetch_arrow_chunk(res), "converted to int64")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)

  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
})

test_that("a chunk whose warning an exiting handler catches is kept", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'd')")
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  expect_identical(
    tryCatch(fetch_arrow_chunk(res, 2), warning = function(w) "exited"),
    "exited"
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)

  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_equal(dbGetRowCount(res), 2L)
  expect_warnings(
    chunk <- fetch_arrow_chunk(res),
    "Column `x`: 1 value of type text converted to int64"
  )
  expect_identical(arrow_values(chunk)$x, c(3, 0))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("a chunk whose warnings fail to build is kept", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT column1 AS x FROM (VALUES (1), ('a'))")
  local_mocked_bindings(warn_coercions = function(coercions) stop("No memory"))

  expect_error(fetch_arrow_chunk(res), "No memory")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)

  chunk <- fetch_arrow_chunk(res)
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
})

test_that("chunks kept from a handler come back in the order of their rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'd')")
  sql <- "SELECT x FROM t ORDER BY id"
  exit <- function(w) NULL

  # The handler's fetch is kept, the fetch it handles returns
  res <- local_arrow_result(con, sql)
  chunk <- withCallingHandlers(
    fetch_arrow_chunk(res, 2),
    warning = function(w) {
      tryCatch(fetch_arrow_chunk(res, 2), warning = exit)
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(3, 0))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
  dbClearResult(res)

  # Both are kept
  res <- local_arrow_result(con, sql)
  tryCatch(
    withCallingHandlers(
      fetch_arrow_chunk(res, 2),
      warning = function(w) tryCatch(fetch_arrow_chunk(res, 2), warning = exit)
    ),
    warning = exit
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_equal(dbGetRowCount(res), 2L)
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(3, 0))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("a handler that clears the result drops the chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'), (3))"

  res <- local_arrow_result(con, sql)
  expect_identical(
    tryCatch(
      withCallingHandlers(
        fetch_arrow_chunk(res, 2),
        warning = function(w) dbClearResult(res)
      ),
      warning = function(w) "exited"
    ),
    "exited"
  )
  expect_false(dbIsValid(res))
  expect_error(fetch_arrow_chunk(res), "Invalid result set")
  gc()

  withr::local_options(warn = 2)
  res <- local_arrow_result(con, sql)
  expect_error(
    withCallingHandlers(
      fetch_arrow_chunk(res, 2),
      warning = function(w) dbClearResult(res)
    ),
    "converted to int64"
  )
  expect_false(dbIsValid(res))
  gc()
})

test_that("a new execution drops the kept chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 4)")
  res <- local_arrow_result(con, "SELECT x FROM t WHERE id >= ? ORDER BY id")

  dbBind(res, list(1))
  expect_identical(
    tryCatch(fetch_arrow_chunk(res, 2), warning = function(w) "exited"),
    "exited"
  )
  expect_equal(dbGetRowCount(res), 0L)
  dbBind(res, list(3))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, c(3, 4))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)

  # Also when a handler binds before it exits
  dbBind(res, list(1))
  expect_identical(
    tryCatch(
      withCallingHandlers(
        fetch_arrow_chunk(res, 2),
        warning = function(w) dbBind(res, list(4))
      ),
      warning = function(w) "exited"
    ),
    "exited"
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$x, 4)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("clearing the result frees a kept chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  withr::local_options(warn = 2)

  res <- dbSendQuery(con, "SELECT column1 AS x FROM (VALUES (1), ('a'))")
  expect_error(fetch_arrow_chunk(res), "converted to int64")
  expect_equal(dbGetRowCount(res), 0L)
  dbClearResult(res)
  expect_false(dbIsValid(res))
  expect_error(fetch_arrow_chunk(res), "Invalid result set")
})
