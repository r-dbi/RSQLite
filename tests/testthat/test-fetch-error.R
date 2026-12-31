# An error that leaves a fetch completes the result,
# so that no later fetch restarts the statement from its first row.
# The condition of an SQLite error carries the rows that the failed fetch read,
# and they count;
# the rows of a fetch that fails otherwise are not returned and don't count.

test_that("an error in the middle of a result completes it", {
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  withr::defer(dbClearResult(res))

  expect_equal(dbFetch(res, n = 3)$id, 1:3)
  # The step onto row 5 is one of this fetch's own steps,
  # not one past its last row, so the error comes from this fetch
  err <- expect_error(dbFetch(res, n = 3), "malformed JSON")
  expect_equal(err$rows$id, 4L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)

  # The statement is not restarted from the first row
  out <- dbFetch(res)
  expect_equal(nrow(out), 0L)
  expect_named(out, c("id", "j"))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)

  # The structure stays available
  out <- dbFetch(res, n = 0)
  expect_equal(nrow(out), 0L)
  expect_named(out, c("id", "j"))
  info <- dbColumnInfo(res)
  expect_equal(info$name, c("id", "j"))
  expect_equal(info$type, c("integer", "character"))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("an error in a later parameter set completes the result", {
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1 WHERE id >= ?")
  withr::defer(dbClearResult(res))

  dbBind(res, list(c(6L, 1L)))
  expect_equal(dbFetch(res, n = 1)$id, 6L)
  err <- expect_error(dbFetch(res), "malformed JSON")
  expect_equal(err$rows$id, 1:4)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 5L)
  expect_equal(nrow(dbFetch(res)), 0L)
  expect_equal(dbGetRowCount(res), 5L)

  # A new bind makes the result usable again
  dbBind(res, list(6L))
  expect_false(dbHasCompleted(res))
  expect_equal(dbFetch(res)$id, 6L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("a later parameter set that fails to bind is not run with NULL", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(list(as.raw(1), as.raw(seq_len(31)))))
  err <- expect_error(dbFetch(res), "too big")
  expect_equal(err$rows$x, blob::blob(as.raw(1)))
  expect_true(dbHasCompleted(res))
  expect_equal(nrow(dbFetch(res)), 0L)
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("a write that fails in a fetch is not run again", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER CHECK (x > 0))")

  res <- dbSendQuery(con, "INSERT INTO k VALUES (?) RETURNING x")

  # The second parameter set fails while the fetch steps on
  dbBind(res, list(c(1L, -2L, 3L)))
  err <- expect_error(dbFetch(res), "CHECK constraint failed")
  expect_equal(err$rows$x, 1L)
  expect_true(dbHasCompleted(res))
  expect_equal(nrow(expect_no_error(dbFetch(res))), 0L)
  expect_equal(dbGetRowCount(res), 1L)

  # The second parameter set fails in the step past the last row of a fetch,
  # which raises the error at once because the statement writes:
  # the row of the fetch comes with the error
  dbBind(res, list(c(4L, -5L, 6L)))
  err <- expect_error(dbFetch(res, n = 1), "CHECK constraint failed")
  expect_equal(err$rows$x, 4L)
  expect_true(dbHasCompleted(res))
  expect_equal(nrow(expect_no_error(dbFetch(res))), 0L)
  expect_equal(dbGetRowCount(res), 1L)
  dbClearResult(res)

  expect_equal(dbGetQuery(con, "SELECT x FROM k")$x, c(1L, 4L))
})

test_that("a fetch doesn't run a write again after its dbBind() failed", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x)")

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)

  res <- dbSendQuery(con2, "INSERT INTO t VALUES (?) RETURNING x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # The first step of the bind fails, and the lock is gone before the fetch
  dbExecute(con, "BEGIN EXCLUSIVE")
  expect_error(dbBind(res, list(1)), "database is locked")
  dbExecute(con, "COMMIT")

  # The result is left unbound
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0L)
  expect_error(dbFetch(res), "needs to be bound")
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
})

test_that("a result that a failed step completes holds no lock", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  df <- data.frame(id = 1:6, v = c("[1]", "[2]", "[3]", "[4]", "oops", "[6]"))
  dbWriteTable(con, "t1", df)

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)

  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # While the result reads, its statement holds a read lock
  expect_equal(dbFetch(res, n = 2)$id, 1:2)
  expect_error(dbExecute(con2, "INSERT INTO t1 VALUES (7, '[7]')"), "locked")

  expect_error(dbFetch(res, n = 3), "malformed JSON")
  expect_true(dbHasCompleted(res))
  expect_equal(dbExecute(con2, "INSERT INTO t1 VALUES (7, '[7]')"), 1L)
  expect_equal(nrow(dbFetch(res)), 0L)
})

test_that("a result that a kept error completes holds no lock", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  df <- data.frame(id = 1:6, v = c("[1]", "[2]", "[3]", "[4]", "oops", "[6]"))
  dbWriteTable(con, "t1", df)

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)

  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # The step past row 4 fails, and the next fetch raises its error
  expect_equal(dbFetch(res, n = 4)$id, 1:4)
  expect_error(dbFetch(res), "malformed JSON")
  expect_true(dbHasCompleted(res))
  expect_equal(dbExecute(con2, "INSERT INTO t1 VALUES (7, '[7]')"), 1L)

  # The statement is not restarted from the first row
  expect_equal(nrow(dbFetch(res)), 0L)
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("a warning made an error loses the rows of its fetch only", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE m (x)")
  dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4), (5)")

  res <- dbSendQuery(con, "SELECT x FROM m")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_equal(dbFetch(res, n = 2)$x, 1:2)
  # The mixed types in the next rows give a warning, made an error here,
  # once the fetch has read these rows: they are lost but counted,
  # and the next fetch goes on after them
  withr::with_options(
    list(warn = 2),
    expect_error(dbFetch(res, n = 2), "mixed type")
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
  expect_equal(dbFetch(res)$x, 5L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 5L)
})

test_that("a warning made an error leaves the result reading", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE m (x)")
  dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4), (5)")

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)

  res <- dbSendQuery(con, "SELECT x FROM m")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # While the result reads, its statement holds a read lock
  expect_equal(dbFetch(res, n = 2)$x, 1:2)
  expect_error(dbExecute(con2, "INSERT INTO m VALUES (6)"), "locked")

  withr::with_options(
    list(warn = 2),
    expect_error(dbFetch(res, n = 2), "mixed type")
  )
  expect_false(dbHasCompleted(res))
  expect_error(dbExecute(con2, "INSERT INTO m VALUES (6)"), "locked")

  # Once the result is complete, its statement holds no lock on the database
  expect_equal(dbFetch(res)$x, 5L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbExecute(con2, "INSERT INTO m VALUES (6)"), 1L)
})

test_that("a handler that leaves a fetch on a warning loses the rows of that fetch only", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE m (x)")
  dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4), (5)")

  res <- dbSendQuery(con, "SELECT x FROM m")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_equal(dbFetch(res, n = 2)$x, 1:2)
  expect_equal(
    tryCatch(dbFetch(res, n = 2), warning = function(w) "left"),
    "left"
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
  expect_equal(dbFetch(res)$x, 5L)
  expect_true(dbHasCompleted(res))
})

test_that("a date that can't be parsed loses the rows of its fetch only if warnings are errors", {
  con <- dbConnect(SQLite(), ":memory:", extended_types = TRUE)
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE d (x DATE)")
  dbExecute(
    con,
    "INSERT INTO d VALUES ('2026-01-01'), ('2026-01-02'), ('oops'), ('2026-01-04'), ('2026-01-05')"
  )

  res <- dbSendQuery(con, "SELECT x FROM d")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # Row 3 is not a date, which gives a warning, made an error here,
  # once the fetch has read rows 3 and 4.
  # A loop that handles the error goes on after them, and ends:
  # row 3 is not converted again.
  out <- list()
  n_errors <- 0L
  withr::with_options(list(warn = 2), {
    for (i in 1:10) {
      if (dbHasCompleted(res)) break
      tryCatch(
        out <- c(out, list(dbFetch(res, n = 2))),
        error = function(e) n_errors <<- n_errors + 1L
      )
    }
  })
  expect_true(dbHasCompleted(res))
  expect_equal(n_errors, 1L)
  expect_equal(
    do.call(rbind, out)$x,
    as.Date(c("2026-01-01", "2026-01-02", "2026-01-05"))
  )
  expect_equal(dbGetRowCount(res), 5L)
  expect_equal(nrow(dbFetch(res)), 0L)
})

test_that("a warning made an error leaves the error kept past its rows", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE m (x, v)")
  dbExecute(con, "INSERT INTO m VALUES (1, '[1]'), ('a', '[2]'), (3, 'oops')")

  res <- dbSendQuery(con, "SELECT x, json(v) AS j FROM m")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_equal(dbFetch(res, n = 1)$x, 1L)
  # The step past row 2 fails, and its error is kept for the next fetch;
  # the warning about row 2 comes after, made an error here
  withr::with_options(
    list(warn = 2),
    expect_error(dbFetch(res, n = 1), "mixed type")
  )
  expect_false(dbHasCompleted(res))
  err <- expect_error(dbFetch(res), "malformed JSON", class = "RSQLite_error")
  expect_equal(nrow(err$rows), 0L)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
})

test_that("an interrupt completes the result of a fetch", {
  skip_on_cran()
  skip_if(getRversion() < "4.0")
  skip_unless_callr_loads_tested_rsqlite()

  # A busy machine, or a run under ASan or valgrind, can take many seconds
  # to start the session or to stop after the interrupt.
  # Both waits end as soon as the session is ready.
  timeout_ms <- 60000

  session <- callr::r_session$new(wait_timeout = timeout_ms)
  on.exit(session$close(), add = TRUE)
  session$run(function() {
    .GlobalEnv$con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    .GlobalEnv$res <- DBI::dbSendQuery(
      .GlobalEnv$con,
      "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s)
       SELECT x FROM s LIMIT 50000000"
    )
    NULL
  })

  # The interrupt is sent only once the fetch has begun
  started <- tempfile()
  on.exit(unlink(started), add = TRUE)
  session$call(
    function(started) {
      tryCatch(
        {
          file.create(started)
          DBI::dbFetch(.GlobalEnv$res, n = -1)
        },
        interrupt = function(e) {
          writeLines("interrupted")
        }
      )
      writeLines("done")
    },
    list(started)
  )

  deadline <- Sys.time() + timeout_ms / 1000
  while (!file.exists(started) && Sys.time() < deadline) {
    Sys.sleep(0.05)
  }
  expect_true(file.exists(started))
  expect_equal(session$poll_process(500), "timeout")
  expect_equal(session$get_state(), "busy")

  expect_true(session$interrupt())

  expect_equal(session$poll_process(timeout_ms), "ready")
  out <- session$read()
  expect_equal(out$code, 200)
  expect_equal(gsub("\r", "", out$stdout), "interrupted\ndone\n")
  expect_equal(session$get_state(), "idle")

  # The rows of the interrupted fetch are lost, and the result has ended
  # instead of going on after them
  state <- session$run(function() {
    list(
      completed = DBI::dbHasCompleted(.GlobalEnv$res),
      count = DBI::dbGetRowCount(.GlobalEnv$res),
      rows = nrow(DBI::dbFetch(.GlobalEnv$res))
    )
  })
  expect_true(state$completed)
  expect_equal(state$count, 0L)
  expect_equal(state$rows, 0L)
})
