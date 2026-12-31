test_that("warning on dbFetch if result set open", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))

  res <- dbSendQuery(con, "SELECT 1;")
  expect_false(dbHasCompleted(res))

  expect_warning(dbGetQuery(con, "SELECT 1;"), "pending rows")

  expect_warning(dbClearResult(res), "Expired")
})

test_that("accessing cleared result throws error", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))

  res <- dbSendQuery(con, "SELECT 1;")
  dbClearResult(res)

  expect_error(dbFetch(res), "Invalid result set")
  expect_error(dbGetInfo(res), "closed")
})

test_that("internal result functions refuse a pointer that isn't a result's", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))

  # Before #876, these read a connection's memory as a result's,
  # and some crashed R
  expect_error(result_fetch(con@ptr, 1L), "Invalid result set")
  expect_error(result_has_completed(con@ptr), "Invalid result set")
  expect_error(result_get_placeholder_names(con@ptr), "Invalid result set")
  expect_error(result_valid(con@ptr), "Invalid result set")
  expect_error(result_release(con@ptr), "Invalid result set")
  expect_true(dbIsValid(con))

  res <- dbSendQuery(con, "SELECT 1")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  expect_true(result_valid(res@ptr))

  # A result saved and restored holds NULL but still is a result
  path <- tempfile(fileext = ".rds")
  on.exit(unlink(path), add = TRUE)
  saveRDS(res, path)
  restored <- readRDS(path)
  expect_false(dbIsValid(restored))
  expect_error(dbFetch(restored), "Invalid result set")
  expect_error(result_get_placeholder_names(restored@ptr), "Invalid result set")
})

test_that("an untagged pointer that holds NULL is an expired result", {
  # As in a result object made with new(),
  # or saved by an RSQLite that didn't tag its results
  res <- new("SQLiteResult")
  expect_false(dbIsValid(res))
  expect_warning(expect_true(dbClearResult(res)), "Expired")

  untagged <- new("SQLiteResult", ptr = new("externalptr"))
  restored <- unserialize(serialize(untagged, NULL))
  expect_false(dbIsValid(restored))
  expect_warning(expect_true(dbClearResult(restored)), "Expired")
  expect_null(result_release(restored@ptr))
  expect_error(dbFetch(restored), "Invalid result set")
})

# A handler that frees a result while its fetch or bind runs crashes R
# if the guard fails, so these tests run the handler in another session.

test_that("a handler can't clear a result while its fetch runs", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    DBI::dbExecute(con, "CREATE TABLE m (x)")
    DBI::dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4), (5)")
    res <- DBI::dbSendQuery(con, "SELECT x FROM m")
    DBI::dbFetch(res, n = 2)

    # The mixed types of the next rows give a warning
    error <- tryCatch(
      withCallingHandlers(
        DBI::dbFetch(res, n = 2),
        warning = function(w) {
          DBI::dbClearResult(res)
          stop("not reached")
        }
      ),
      error = conditionMessage
    )
    valid <- DBI::dbIsValid(res)
    DBI::dbFetch(res)
    DBI::dbClearResult(res)
    list(error = error, valid = valid)
  })

  expect_match(
    out$error,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
})

test_that("a handler can't clear a result and muffle the warning of its fetch", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:", extended_types = TRUE)
    DBI::dbExecute(con, "CREATE TABLE d (x DATE)")
    DBI::dbExecute(
      con,
      "INSERT INTO d VALUES ('2026-01-01'), ('oops'), ('2026-01-03')"
    )
    res <- DBI::dbSendQuery(con, "SELECT x FROM d")

    # The muffled fetch would go on with the statement of the cleared result
    error <- tryCatch(
      withCallingHandlers(
        DBI::dbFetch(res),
        warning = function(w) {
          DBI::dbClearResult(res)
          invokeRestart("muffleWarning")
        }
      ),
      error = conditionMessage
    )
    valid <- DBI::dbIsValid(res)
    DBI::dbClearResult(res)
    list(error = error, valid = valid)
  })

  expect_match(
    out$error,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
})

test_that("a handler of `rlang::try_fetch()` can't clear a result while its fetch runs", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:", extended_types = TRUE)
    DBI::dbExecute(con, "CREATE TABLE d (x DATE)")
    DBI::dbExecute(
      con,
      "INSERT INTO d VALUES ('2026-01-01'), ('oops'), ('2026-01-03')"
    )
    res <- DBI::dbSendQuery(con, "SELECT x FROM d")

    # The handler runs before the fetch is left
    error <- tryCatch(
      rlang::try_fetch(
        DBI::dbFetch(res),
        warning = function(cnd) {
          DBI::dbClearResult(res)
          NULL
        }
      ),
      error = conditionMessage
    )
    valid <- DBI::dbIsValid(res)
    DBI::dbClearResult(res)
    list(error = error, valid = valid)
  })

  expect_match(
    out$error,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
})

test_that("a handler can't clear a result while its column info is read", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:", extended_types = TRUE)
    DBI::dbExecute(con, "CREATE TABLE d (x DATE)")
    DBI::dbExecute(con, "INSERT INTO d VALUES ('oops'), ('2026-01-02')")
    res <- DBI::dbSendQuery(con, "SELECT x FROM d")

    # The column info converts the first row, which warns
    error <- tryCatch(
      withCallingHandlers(
        DBI::dbColumnInfo(res),
        warning = function(w) {
          DBI::dbClearResult(res)
          invokeRestart("muffleWarning")
        }
      ),
      error = conditionMessage
    )
    valid <- DBI::dbIsValid(res)
    rows <- suppressWarnings(DBI::dbFetch(res))
    DBI::dbClearResult(res)
    list(error = error, valid = valid, rows = rows)
  })

  expect_match(
    out$error,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
  # Reading the column info fetches no row
  expect_equal(out$rows$x, as.Date(c(NA, "2026-01-02")))
})

test_that("a handler can't clear a result that warns it is no query", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    res <- DBI::dbSendQuery(con, "CREATE TABLE t (x)")

    error <- tryCatch(
      withCallingHandlers(
        DBI::dbFetch(res),
        warning = function(w) {
          DBI::dbClearResult(res)
          invokeRestart("muffleWarning")
        }
      ),
      error = conditionMessage
    )
    valid <- DBI::dbIsValid(res)
    DBI::dbClearResult(res)
    list(error = error, valid = valid)
  })

  expect_match(
    out$error,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
})

test_that("a busy handler can't clear the result whose bind waits for it", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    path <- tempfile(fileext = ".sqlite")
    con <- DBI::dbConnect(RSQLite::SQLite(), path)
    DBI::dbExecute(con, "CREATE TABLE t (x)")
    DBI::dbExecute(con, "INSERT INTO t VALUES (1)")

    con2 <- DBI::dbConnect(RSQLite::SQLite(), path)
    res <- DBI::dbSendQuery(con2, "SELECT x FROM t WHERE x = ?")

    # The busy handler swallows errors, the message is kept here
    cleared <- NULL
    RSQLite::sqliteSetBusyHandler(con2, function(n) {
      cleared <<- tryCatch(DBI::dbClearResult(res), error = conditionMessage)
      0L
    })

    DBI::dbExecute(con, "BEGIN EXCLUSIVE")
    error <- tryCatch(DBI::dbBind(res, list(1)), error = conditionMessage)
    DBI::dbExecute(con, "COMMIT")

    valid <- DBI::dbIsValid(res)
    DBI::dbBind(res, list(1))
    rows <- DBI::dbFetch(res)
    DBI::dbClearResult(res)
    list(error = error, cleared = cleared, valid = valid, rows = rows)
  })

  expect_match(out$error, "locked")
  expect_match(
    out$cleared,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  expect_true(out$valid)
  expect_equal(out$rows$x, 1)
})

test_that("a handler can't use a result while its fetch runs", {
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:", extended_types = TRUE)
    DBI::dbExecute(con, "CREATE TABLE d (x DATE)")
    DBI::dbExecute(
      con,
      "INSERT INTO d VALUES ('2026-01-01'), ('oops'), ('2026-01-03'), ('2026-01-04')"
    )
    res <- DBI::dbSendQuery(con, "SELECT x FROM d")

    # A fetch, a bind or the column info would step the statement
    # under the running fetch.
    # A new query on the connection would clear the result first.
    inner <- list()
    rows <- withCallingHandlers(
      DBI::dbFetch(res),
      warning = function(w) {
        inner$fetch <<- tryCatch(DBI::dbFetch(res), error = conditionMessage)
        inner$bind <<- tryCatch(DBI::dbBind(res, list()), error = conditionMessage)
        inner$info <<- tryCatch(DBI::dbColumnInfo(res), error = conditionMessage)
        inner$query <<- tryCatch(
          suppressWarnings(DBI::dbGetQuery(con, "SELECT 1")),
          error = conditionMessage
        )
        invokeRestart("muffleWarning")
      }
    )
    count <- DBI::dbGetRowCount(res)
    DBI::dbClearResult(res)
    list(inner = inner, rows = rows, count = count)
  })

  for (call in c("fetch", "bind", "info")) {
    expect_match(
      out$inner[[call]],
      "Can't fetch from or bind to a result, or read its column info, while one of its fetches or binds is running",
      info = call
    )
  }
  expect_match(
    out$inner$query,
    "Can't clear a result, or send a query on its connection, while one of its fetches or binds is running"
  )
  # The fetch goes on unaffected
  expect_equal(
    out$rows$x,
    as.Date(c("2026-01-01", NA, "2026-01-03", "2026-01-04"))
  )
  expect_equal(out$count, 4L)
})

test_that("a result can be cleared once its fetch is left", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE m (x)")
  dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4), (5)")

  # An exiting handler runs after the fetch is left
  res <- dbSendQuery(con, "SELECT x FROM m")
  expect_true(tryCatch(
    dbFetch(res),
    warning = function(w) dbClearResult(res)
  ))
  expect_false(dbIsValid(res))

  # A fetch left with an error
  res <- dbSendQuery(con, "SELECT x FROM m")
  withr::with_options(
    list(warn = 2),
    expect_error(dbFetch(res), "mixed type")
  )
  expect_true(dbClearResult(res))
  expect_false(dbIsValid(res))
})

test_that("a result is valid until it is cleared, and can be cleared once", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT 1 AS a")
  expect_true(dbIsValid(res))
  expect_true(dbClearResult(res))
  expect_false(dbIsValid(res))

  expect_warning(
    out <- dbClearResult(res),
    "^Expired, result set already closed$"
  )
  expect_true(out)
  expect_false(dbIsValid(res))
})

test_that("a cleared result fails with the same error everywhere", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS a")
  dbClearResult(res)

  invalid <- "^Invalid result set$"
  expect_error(dbFetch(res), invalid)
  expect_error(dbBind(res, list(1)), invalid)
  expect_error(dbHasCompleted(res), invalid)
  expect_error(dbGetRowCount(res), invalid)
  expect_error(dbGetRowsAffected(res), invalid)
  expect_error(dbColumnInfo(res), invalid)
  expect_error(result_get_placeholder_names(res@ptr), invalid)
  expect_error(dbGetInfo(res), "^Expired, result set already closed$")
})

test_that("sending a query clears the open result of the connection", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT 1 AS a")
  expect_warning(
    res2 <- dbSendQuery(con, "SELECT 2 AS b"),
    "^Closing open result set, pending rows$"
  )
  on.exit(dbClearResult(res2), add = TRUE, after = FALSE)

  expect_false(dbIsValid(res))
  expect_error(dbFetch(res), "^Invalid result set$")
  expect_true(dbIsValid(res2))
  expect_equal(dbFetch(res2), data.frame(b = 2L))
})

test_that("a result collected without being cleared lets go of its connection", {
  con <- dbConnect(SQLite(), ":memory:")

  # The connection keeps the result objects of dbSendQuery(),
  # so the external pointer is created and dropped alone
  ptr <- result_create(con@ptr, "SELECT 1 AS a", FALSE)
  rm(ptr)
  invisible(gc())

  expect_equal(dbGetQuery(con, "SELECT 2 AS b"), data.frame(b = 2L))
  # No result is left in use
  expect_silent(dbDisconnect(con))
  expect_false(dbIsValid(con))
})

test_that("disconnecting with an open result warns, the result holds the connection", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  dbExecute(con, "CREATE TABLE t (x)")
  dbExecute(con, "INSERT INTO t VALUES (1), (2)")

  res <- dbSendQuery(con, "SELECT 1 AS a")
  # Reads the first of two rows, which keeps a read lock on the database
  ptr <- result_create(con@ptr, "SELECT x FROM t", FALSE)

  expect_warning(
    dbDisconnect(con),
    paste0(
      "^There are 2 result in use\\. ",
      "The connection will be released when they are closed$"
    )
  )
  expect_false(dbIsValid(con))
  expect_true(dbIsValid(res))

  expect_equal(dbFetch(res), data.frame(a = 1L))
  expect_silent(dbClearResult(res))
  expect_false(dbIsValid(res))

  # The last result keeps the database locked until it is collected.
  # This relies on the default rollback journal, in which a reader blocks a writer,
  # and on no busy timeout, with which the write would wait instead of failing.
  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE, after = FALSE)
  expect_error(dbExecute(con2, "INSERT INTO t VALUES (3)"), "database is locked")
  rm(ptr)
  invisible(gc())
  expect_equal(dbExecute(con2, "INSERT INTO t VALUES (3)"), 1L)
})
