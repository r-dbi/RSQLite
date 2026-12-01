# How long the Arrow stream of read_arrow_stream() lives:
# it holds its result until it has ended, failed or been released,
# see src/SqliteArrowStream.cpp

test_that("a stream reads on once R has collected its result and connection", {
  skip_if_not_installed("nanoarrow")
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 5)",
    "SELECT x FROM s"
  )

  # Collected before the first call
  stream <- read_arrow_stream(dbSendQuery(dbConnect(SQLite()), sql), 2)
  gc()
  expect_identical(arrow_values(stream$get_next())$x, c(1, 2))
  gc()
  expect_identical(arrow_values(stream$get_next())$x, c(3, 4))
  expect_identical(arrow_values(stream$get_next())$x, 5)
  expect_null(stream$get_next())
  expect_identical(stream$get_schema()$children$x$format, "l")
  stream$release()

  # Collected between two calls, also after dbDisconnect()
  for (disconnect in c(FALSE, TRUE)) {
    con <- dbConnect(SQLite())
    res <- dbSendQuery(con, sql)
    stream <- read_arrow_stream(res, 3)
    expect_identical(arrow_values(stream$get_next())$x, c(1, 2, 3))
    if (disconnect) {
      expect_warning(dbDisconnect(con), "There are 1 result in use")
    }
    rm(con, res)
    gc()
    expect_identical(arrow_values(stream$get_next())$x, c(4, 5))
    expect_null(stream$get_next())
  }

  # Collected together with the stream, or after it, at any point of it
  for (calls in 0:2) {
    stream <- read_arrow_stream(dbSendQuery(dbConnect(SQLite()), sql), 3)
    for (i in seq_len(calls)) stream$get_next()
    rm(stream)
    gc()

    con <- dbConnect(SQLite())
    res <- dbSendQuery(con, sql)
    stream <- read_arrow_stream(res, 3)
    for (i in seq_len(calls)) stream$get_next()
    rm(stream)
    gc()
    expect_true(dbIsValid(res))
    expect_true(dbClearResult(res))
    expect_silent(dbDisconnect(con))
  }
})

test_that("clearing a result ends its stream and frees the statement at once", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(con))
  dbWriteTable(con, "t", data.frame(x = 1:3))
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))
  cleared <- stream_error(
    "EINVAL",
    "Can't read an Arrow stream after its result has been cleared."
  )

  # The statement of a stream that has started holds a read lock:
  # another connection can't write, and the same one couldn't drop the table,
  # which dbExecute() can only try once the result is cleared
  writes <- function() {
    tryCatch(
      dbExecute(other, "INSERT INTO t VALUES (0)") == 1,
      error = function(e) FALSE
    )
  }
  drops <- function() {
    tryCatch(
      {
        dbExecute(con, "DROP TABLE t")
        dbWriteTable(con, "t", data.frame(x = 1:3))
        TRUE
      },
      error = function(e) FALSE
    )
  }
  local_started_stream <- function(envir = parent.frame()) {
    res <- dbSendQuery(con, "SELECT x FROM t ORDER BY x")
    stream <- read_arrow_stream(res, 1)
    expect_identical(arrow_values(stream$get_next())$x, 1)
    expect_false(writes())
    list(res = res, stream = stream)
  }

  # Cleared, then read and released
  s <- local_started_stream()
  dbClearResult(s$res)
  expect_true(writes())
  expect_true(drops())
  expect_error(s$stream$get_next(), cleared, fixed = TRUE)
  expect_error(s$stream$get_next(), cleared, fixed = TRUE)
  expect_identical(s$stream$get_schema()$children$x$format, "l")
  s$stream$release()

  # Cleared by the next query on the connection, then collected
  s <- local_started_stream()
  expect_warning(
    res <- dbSendQuery(con, "SELECT 1 AS y"),
    "Closing open result set"
  )
  dbClearResult(res)
  expect_true(writes())
  expect_true(drops())
  expect_error(s$stream$get_next(), cleared, fixed = TRUE)
  rm(s)
  gc()

  # Released, then cleared: the result is as the stream left it
  s <- local_started_stream()
  s$stream$release()
  expect_true(dbIsValid(s$res))
  expect_false(writes())
  expect_error(dbFetch(s$res), class = "RSQLite_error_fetch_kind")
  expect_identical(arrow_values(fetch_arrow_chunk(s$res))$x, c(2, 3))
  dbClearResult(s$res)
  expect_true(writes())
})

test_that("a stream outlives dbDisconnect(), which closes the database after it", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  dbWriteTable(con, "t", data.frame(x = 1:4))
  dbDisconnect(con)
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))
  inserts <- function() {
    tryCatch(
      dbExecute(other, "INSERT INTO t VALUES (0)") == 1,
      error = function(e) FALSE
    )
  }

  # A transaction left open by dbDisconnect() is rolled back
  # only once the database is closed:
  # after the stream has ended and R has cleared the result,
  # or once R has cleared it
  for (stream_last in c(FALSE, TRUE)) {
    con <- dbConnect(SQLite(), path)
    dbBegin(con)
    dbExecute(con, "INSERT INTO t VALUES (99)")
    res <- dbSendQuery(con, "SELECT x FROM t WHERE x > 0 ORDER BY x")
    stream <- read_arrow_stream(res, 3)
    expect_identical(arrow_values(stream$get_next())$x, c(1, 2, 3))
    expect_warning(dbDisconnect(con), "There are 1 result in use")
    expect_false(dbIsValid(con))

    # The stream reads on
    expect_identical(arrow_values(stream$get_next())$x, c(4, 99))
    expect_false(inserts())
    if (stream_last) {
      # Clearing finalizes the statement, and the stream no longer holds
      # the database open
      dbClearResult(res)
      expect_true(inserts())
      stream$release()
    } else {
      expect_null(stream$get_next())
      expect_false(inserts())
      dbClearResult(res)
    }
    expect_true(inserts())
    expect_identical(dbGetQuery(other, "SELECT COUNT(*) AS n FROM t WHERE x = 99")$n, 0L)
    rm(stream)
  }
})

test_that("dbDisconnect() releases an R busy handler while a stream lives", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))
  dbWriteTable(other, "t", data.frame(x = 1:3))
  inserts <- function() {
    tryCatch(
      dbExecute(other, "INSERT INTO t VALUES (0)") == 1,
      error = function(e) FALSE
    )
  }

  # A handler that refers to the stream would keep it alive,
  # and the database locked, if the connection kept the handler
  read_with_handler <- function() {
    con <- dbConnect(SQLite(), path)
    res <- dbSendQuery(con, "SELECT x FROM t")
    stream <- read_arrow_stream(res, 1)
    stream$get_next()
    sqliteSetBusyHandler(con, function(n) {
      stream
      0L
    })
    expect_warning(dbDisconnect(con), "There are 1 result in use")
    expect_false(inserts())
    invisible()
  }
  read_with_handler()
  gc()
  gc()
  expect_true(inserts())

  # Also without a stream: a step of a result left open by dbDisconnect()
  # fails at once rather than call the released handler
  calls <- 0
  con <- dbConnect(SQLite(), path)
  sqliteSetBusyHandler(con, function(n) {
    calls <<- calls + 1
    0L
  })
  res <- dbSendQuery(con, "SELECT x FROM t WHERE x > ?")
  expect_warning(dbDisconnect(con), "There are 1 result in use")
  dbExecute(other, "BEGIN EXCLUSIVE")
  expect_error(dbBind(res, list(0)))
  dbExecute(other, "ROLLBACK")
  dbClearResult(res)
  expect_identical(calls, 0)
})

test_that("a result that only a stream holds doesn't count as in use", {
  skip_if_not_installed("nanoarrow")
  con <- dbConnect(SQLite())
  res <- dbSendQuery(con, "SELECT 1 AS x")
  stream <- read_arrow_stream(res)
  dbClearResult(res)
  expect_silent(dbDisconnect(con))
  expect_error(stream$get_next(), "has been cleared")
  stream$release()

  # Until the stream drops it, a result that R still holds counts
  con <- dbConnect(SQLite())
  res <- dbSendQuery(con, "SELECT 1 AS x")
  stream <- read_arrow_stream(res)
  stream$release()
  expect_warning(dbDisconnect(con), "There are 1 result in use")
  dbClearResult(res)
})

# A release callback or finalizer that runs once RSQLite's shared library
# is unloaded crashes R, so these tests unload it in another session.
# A stream still held then crashes R when it is released,
# as a chunk or a connection does, which #954 accepts.

test_that("unloading RSQLite releases the streams that R no longer holds", {
  skip_if_not_installed("nanoarrow")
  skip_unless_callr_loads_tested_rsqlite()

  out <- callr::r(function() {
    library(RSQLite)
    loadNamespace("nanoarrow")
    sql <- "SELECT 1 AS x UNION ALL SELECT 2 UNION ALL SELECT 3"

    # A stream released before, with a cleared result
    con <- DBI::dbConnect(SQLite())
    res <- DBI::dbSendQuery(con, sql)
    stream <- RSQLite:::read_arrow_stream(res, 1)
    stream$get_next()
    stream$release()
    DBI::dbClearResult(res)
    DBI::dbDisconnect(con)

    # Streams that R no longer holds, one of a disconnected connection,
    # which .onUnload() releases with its gc()
    stream <- RSQLite:::read_arrow_stream(
      DBI::dbSendQuery(DBI::dbConnect(SQLite()), sql),
      1
    )
    stream$get_next()
    con <- DBI::dbConnect(SQLite())
    stream <- RSQLite:::read_arrow_stream(DBI::dbSendQuery(con, sql), 1)
    stream$get_next()
    suppressWarnings(DBI::dbDisconnect(con))
    rm(stream, con)

    # A stream released on another thread, whose share of its result
    # unloading drops, see R_unload_RSQLite()
    stream <- RSQLite:::read_arrow_stream(
      DBI::dbSendQuery(DBI::dbConnect(SQLite()), sql),
      1
    )
    stream$get_next()
    RSQLite:::result_arrow_stream_thread_start(stream, "release")
    RSQLite:::result_arrow_stream_thread_join()
    rm(stream)

    detach("package:RSQLite", unload = TRUE)
    gc()
    !"RSQLite" %in% loadedNamespaces()
  })

  expect_true(out)
})
