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

test_that("a stream fails once its result is cleared, and frees it", {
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

  # The statement of a stream that has started holds a read lock,
  # so another connection can't write
  writes <- function() {
    tryCatch(
      {
        dbExecute(other, "UPDATE t SET x = x")
        TRUE
      },
      error = function(e) FALSE
    )
  }

  # Cleared, then released
  res <- dbSendQuery(con, "SELECT x FROM t")
  stream <- read_arrow_stream(res, 1)
  expect_identical(arrow_values(stream$get_next())$x, 1)
  dbClearResult(res)
  expect_false(writes())
  stream$release()
  expect_true(writes())

  # Cleared, then read: the stream fails and frees the statement
  res <- dbSendQuery(con, "SELECT x FROM t")
  stream <- read_arrow_stream(res, 1)
  expect_identical(arrow_values(stream$get_next())$x, 1)
  dbClearResult(res)
  expect_error(stream$get_next(), cleared, fixed = TRUE)
  expect_true(writes())
  expect_error(stream$get_next(), cleared, fixed = TRUE)
  expect_identical(stream$get_schema()$children$x$format, "l")
  stream$release()

  # Cleared, then collected
  res <- dbSendQuery(con, "SELECT x FROM t")
  stream <- read_arrow_stream(res, 1)
  stream$get_next()
  dbClearResult(res)
  rm(stream)
  gc()
  expect_true(writes())

  # Released, then cleared: the result is as a stream left it
  res <- dbSendQuery(con, "SELECT x FROM t")
  stream <- read_arrow_stream(res, 1)
  stream$get_next()
  stream$release()
  expect_true(dbIsValid(res))
  expect_false(writes())
  expect_error(dbFetch(res), class = "RSQLite_error_fetch_kind")
  expect_identical(arrow_values(fetch_arrow_chunk(res))$x, c(2, 3))
  dbClearResult(res)
  expect_true(writes())

  # A stream read to its end frees the statement before its release,
  # unless R holds the result
  res <- dbSendQuery(con, "SELECT x FROM t")
  stream <- read_arrow_stream(res)
  stream$get_next()
  expect_null(stream$get_next())
  dbClearResult(res)
  expect_true(writes())
  stream$release()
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
  # only once the database is closed,
  # after the stream has dropped its result and R has cleared it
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
      dbClearResult(res)
      expect_false(inserts())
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

    detach("package:RSQLite", unload = TRUE)
    gc()
    !"RSQLite" %in% loadedNamespaces()
  })

  expect_true(out)
})
