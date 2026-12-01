test_that("dbExecute() runs every parameter set of a statement with RETURNING", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  expect_identical(
    dbExecute(con, "INSERT INTO k VALUES (?) RETURNING x", params = list(1:3)),
    3L
  )
  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1:3)

  expect_identical(
    dbExecute(
      con,
      "UPDATE k SET x = x + 10 WHERE x = ? RETURNING x",
      params = list(1:3)
    ),
    3L
  )
  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 11:13)
})

test_that("dbExecute() counts the rows of a statement with RETURNING", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  # SQLite counts the changes when the statement finishes
  expect_identical(
    dbExecute(con, "INSERT INTO k VALUES (1), (2) RETURNING x"),
    2L
  )
  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1:2)
})

test_that("dbExecute() raises the error of a later parameter set", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  cnd <- expect_error(
    dbExecute(con, "INSERT INTO k VALUES (?) RETURNING x", params = list(c(1L, 1L))),
    "UNIQUE constraint failed: k.x",
    fixed = TRUE,
    class = "RSQLite_error_constraint"
  )
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
  # Each parameter set runs on its own, the first one is kept
  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1L)
})

test_that("dbSendStatement() with RETURNING runs every parameter set in dbBind()", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  res <- dbSendStatement(con, "INSERT INTO k VALUES (?) RETURNING x")
  dbBind(res, list(1:3))
  expect_identical(dbGetRowsAffected(res), 3L)
  expect_true(dbHasCompleted(res))

  # The rows are read and dropped
  expect_warning(
    expect_identical(dbFetch(res), data.frame(x = integer())),
    "rows of a statement sent with `dbSendStatement()` were discarded",
    fixed = TRUE
  )
  expect_identical(dbGetRowCount(res), 0L)
  # The warning comes once per bind
  expect_silent(expect_identical(dbFetch(res), data.frame(x = integer())))

  # A new bind counts its own changes
  dbBind(res, list(4:5))
  expect_identical(dbGetRowsAffected(res), 2L)
  dbClearResult(res)

  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1:5)
})

test_that("a later parameter set that fails leaves a statement with RETURNING unbound", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  res <- dbSendStatement(con, "INSERT INTO k VALUES (?) RETURNING x")
  expect_error(
    dbBind(res, list(c(1L, 2L, 2L, 3L))),
    "UNIQUE constraint failed: k.x",
    fixed = TRUE,
    class = "RSQLite_error_constraint"
  )
  # The state of a failed bind: the changes since the bind count
  expect_false(dbHasCompleted(res))
  expect_identical(dbGetRowsAffected(res), 2L)
  expect_error(dbFetch(res), "needs to be bound")
  dbClearResult(res)

  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1:2)
})

test_that("dbGetQuery() and dbFetch() still return the rows of RETURNING", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  expect_identical(
    dbGetQuery(con, "INSERT INTO k VALUES (?) RETURNING x", params = list(1:3)),
    data.frame(x = 1:3)
  )

  res <- dbSendQuery(con, "INSERT INTO k VALUES (?) RETURNING x")
  dbBind(res, list(4:6))
  expect_identical(dbFetch(res, n = 2), data.frame(x = 4:5))
  expect_identical(dbFetch(res), data.frame(x = 6L))
  dbClearResult(res)

  expect_identical(dbGetQuery(con, "SELECT x FROM k")$x, 1:6)
})

test_that("dbSendStatement() leaves the rows of a read-only statement to dbFetch()", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendStatement(con, "SELECT ? AS a")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, list(1:2))
  expect_identical(dbFetch(res), data.frame(a = 1:2))
})

test_that("dbFetch() warns only if dbSendStatement() dropped rows", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")
  dbExecute(con, "INSERT INTO k VALUES (1)")

  res <- dbSendStatement(con, "DELETE FROM k WHERE x = ? RETURNING x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, list(2:3))
  expect_silent(expect_identical(dbFetch(res), data.frame(x = integer())))

  # A new bind that drops rows warns, once
  dbBind(res, list(1L))
  expect_warning(dbFetch(res), "were discarded")
  expect_silent(dbFetch(res))
})

test_that("dbSendStatement() leaves the rows of EXPLAIN to dbFetch()", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE k (x INTEGER PRIMARY KEY)")

  # EXPLAIN writes nothing, although SQLite doesn't report it read-only
  sql <- "EXPLAIN INSERT INTO k VALUES (1) RETURNING x"
  expected <- dbGetQuery(con, sql)
  expect_gt(nrow(expected), 0L)

  res <- dbSendStatement(con, sql)
  expect_false(dbHasCompleted(res))
  expect_silent(rows <- dbFetch(res))
  expect_identical(rows, expected)
  dbClearResult(res)
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM k")$n, 0L)
})

test_that("a PRAGMA that writes and returns a row runs to the end with dbSendStatement()", {
  path <- tempfile(fileext = ".sqlite")
  on.exit(unlink(path), add = TRUE)
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE, after = FALSE)

  expect_identical(dbExecute(con, "PRAGMA journal_mode = WAL"), 0L)
  expect_identical(dbGetQuery(con, "PRAGMA journal_mode")$journal_mode, "wal")

  # The row is dropped, and dbFetch() says so
  res <- dbSendStatement(con, "PRAGMA journal_mode = DELETE")
  expect_true(dbHasCompleted(res))
  expect_warning(
    rows <- dbFetch(res),
    "Use `dbSendQuery()` or `dbGetQuery()` to fetch them.",
    fixed = TRUE
  )
  expect_identical(names(rows), "journal_mode")
  expect_identical(nrow(rows), 0L)
  dbClearResult(res)
  expect_identical(dbGetQuery(con, "PRAGMA journal_mode")$journal_mode, "delete")

  expect_identical(
    dbGetQuery(con, "PRAGMA journal_mode = WAL"),
    data.frame(journal_mode = "wal")
  )
})

test_that("an interrupt leaves a statement with RETURNING unbound", {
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
    DBI::dbExecute(.GlobalEnv$con, "CREATE TABLE k (x)")
    # Each parameter set counts to 100, so that the bind takes minutes
    .GlobalEnv$res <- DBI::dbSendStatement(
      .GlobalEnv$con,
      "INSERT INTO k SELECT ?1 + 0 * (
         SELECT count(*) FROM (
           WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 100)
           SELECT i FROM c
         )
       ) RETURNING x"
    )
    NULL
  })

  # The interrupt is sent only once the bind has begun
  started <- tempfile()
  on.exit(unlink(started), add = TRUE)
  session$call(
    function(started) {
      tryCatch(
        {
          file.create(started)
          DBI::dbBind(.GlobalEnv$res, list(seq_len(1e7)))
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

  # The state of a failed bind: the changes since the bind count
  state <- session$run(function() {
    list(
      completed = DBI::dbHasCompleted(.GlobalEnv$res),
      affected = DBI::dbGetRowsAffected(.GlobalEnv$res),
      fetch = tryCatch(DBI::dbFetch(.GlobalEnv$res), error = conditionMessage)
    )
  })
  expect_false(state$completed)
  expect_gt(state$affected, 0L)
  expect_match(state$fetch, "needs to be bound")

  # The result binds again, and the table has the rows of both binds
  rebound <- session$run(function() {
    DBI::dbBind(.GlobalEnv$res, list(1:3))
    affected <- DBI::dbGetRowsAffected(.GlobalEnv$res)
    DBI::dbClearResult(.GlobalEnv$res)
    list(
      affected = affected,
      n = DBI::dbGetQuery(.GlobalEnv$con, "SELECT count(*) AS n FROM k")$n
    )
  })
  expect_identical(rebound$affected, 3L)
  expect_identical(rebound$n, state$affected + 3L)
})

test_that("an interrupt stops the parameter sets that a fetch reads ahead", {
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
    # Only the first two parameter sets return a row,
    # each of the others counts to 100, so that reading ahead takes a minute
    .GlobalEnv$res <- DBI::dbSendQuery(
      .GlobalEnv$con,
      "SELECT ?1 AS x WHERE ?1 <= 2 OR (
         SELECT count(*) FROM (
           WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 100)
           SELECT i FROM c
         )
       ) < 0"
    )
    DBI::dbBind(.GlobalEnv$res, list(seq_len(1e7)))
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
          DBI::dbFetch(.GlobalEnv$res, n = 2)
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

  # The interrupt ends the fetch instead of being kept for the next one:
  # the two rows are lost, and the result has ended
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
