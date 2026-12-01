# A fetch reads rows through a row sink, see src/SqliteRowSink.h.
# A sink that declines a row ends the fetch without an error,
# and the next fetch starts with that row.
# result_fetch_declining() fetches through a test-only sink
# that takes `n` rows and declines the next one.

test_that("a sink that declines a row leaves it for the next fetch", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbWriteTable(con, "t", data.frame(a = 1:5))

  res <- dbSendQuery(con, "SELECT a FROM t")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_equal(result_fetch_declining(res@ptr, 2), 2L)
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)

  expect_equal(result_fetch_declining(res@ptr, 0), 0L)
  expect_equal(dbGetRowCount(res), 2L)

  expect_equal(dbFetch(res, n = 2)$a, 3:4)
  expect_equal(dbFetch(res)$a, 5L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 5L)
})

test_that("a sink that takes every row completes the result", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbWriteTable(con, "t", data.frame(a = 1:3))

  res <- dbSendQuery(con, "SELECT a FROM t")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_equal(result_fetch_declining(res@ptr, 10), 3L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbFetch(res)$a, integer())
})

test_that("an error in the row after a declining sink's last one ends that fetch", {
  # The sink declines a row only once the step reaches it,
  # so the step past its last row doesn't read ahead,
  # see `remaining()` in src/SqliteRowSink.h
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  withr::defer(dbClearResult(res))

  expect_error(result_fetch_declining(res@ptr, 4), "malformed JSON")
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
  expect_equal(nrow(dbFetch(res)), 0L)
})

test_that("a declining sink leaves the error of a later row to the next fetch", {
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  withr::defer(dbClearResult(res))

  expect_equal(result_fetch_declining(res@ptr, 3), 3L)
  expect_false(dbHasCompleted(res))
  expect_error(dbFetch(res), "malformed JSON")
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
})
