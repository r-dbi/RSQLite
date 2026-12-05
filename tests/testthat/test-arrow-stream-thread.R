# The Arrow stream of read_arrow_stream() read on a thread other than
# R's main thread, as arrow's scanner or Acero read it,
# through the threads of result_arrow_stream_thread_start(),
# see src/SqliteArrowStream.cpp

test_that("another thread reads a stream to its end, with its rows intact", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < 2500)",
    "SELECT i, i * 0.5 AS r, 'row ' || i AS t,",
    "CAST('b' || i AS BLOB) AS b, CASE WHEN i % 7 = 0 THEN NULL ELSE i END AS n",
    "FROM s"
  )
  expected <- dbGetQuery(con, sql)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 1000)

  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, 0L)
  expect_identical(out$message, NA_character_)
  expect_identical(
    schema_formats(out$schema),
    c(i = "l", r = "g", t = "u", b = "z", n = "l")
  )
  expect_identical(lengths(lapply(out$chunks, arrow_values)), rep(5L, 3))
  values <- do.call(rbind, lapply(out$chunks, arrow_values))
  expect_equal(values$i, expected$i)
  expect_identical(values$r, expected$r)
  expect_identical(values$t, expected$t)
  expect_identical(lapply(values$b, as.raw), lapply(expected$b, as.raw))
  expect_equal(values$n, expected$n)

  # The stream has ended, also for R's main thread, and dropped its result
  expect_null(stream$get_next())
  expect_identical(stream_on_thread(stream, "get_next")$chunks, list())
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2500)
  stream$release()
})

test_that("a stream reads on from one thread to another", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 5) SELECT x FROM s"
  )
  stream <- read_arrow_stream(res, 2)

  out <- stream_on_thread(stream, "get_schema")
  expect_identical(out$code, 0L)
  expect_identical(schema_formats(out$schema), c(x = "l"))
  expect_identical(arrow_values(stream$get_next())$x, c(1, 2))
  out <- stream_on_thread(stream, "get_next")
  expect_identical(arrow_values(out$chunks[[1]])$x, c(3, 4))
  expect_identical(arrow_values(stream$get_next())$x, 5)
  expect_identical(stream_on_thread(stream, "get_next")$code, 0L)
  expect_null(stream$get_next())
  stream$release()
})

test_that("R's calls on a result fail at once while another thread reads a stream of it", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 5) SELECT x FROM s"
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 3)
  other <- read_arrow_stream(res, 3)
  in_use <- paste(
    "Can't use a result while another thread reads an Arrow stream of it.",
    "Try again once the read has returned."
  )

  result_set_pause_after_rows(res@ptr, 2)
  result_arrow_stream_thread_start(stream, "get_next")
  withr::defer(result_arrow_stream_thread_join())
  expect_true(result_arrow_stream_thread_wait())

  # Paused in the middle of a chunk
  expect_error(dbFetch(res), in_use, fixed = TRUE)
  expect_error(fetch_arrow_chunk(res), in_use, fixed = TRUE)
  expect_error(dbHasCompleted(res), in_use, fixed = TRUE)
  expect_error(dbGetRowCount(res), in_use, fixed = TRUE)
  expect_error(dbColumnInfo(res), in_use, fixed = TRUE)
  expect_error(dbBind(res, list()), in_use, fixed = TRUE)
  expect_error(read_arrow_stream(res), in_use, fixed = TRUE)
  expect_error(dbClearResult(res), in_use, fixed = TRUE)
  expect_error(
    expect_warning(dbSendQuery(con, "SELECT 1"), "Closing open result set"),
    in_use,
    fixed = TRUE
  )
  expect_error(
    stream$get_next(),
    stream_error(
      "EBUSY",
      "Can't read an Arrow stream while one of its calls is running, as from a warning handler or on another thread."
    ),
    fixed = TRUE
  )
  expect_error(other$get_next(), stream_error("EBUSY", in_use), fixed = TRUE)

  out <- result_arrow_stream_thread_join()
  expect_identical(out$code, 0L)
  expect_identical(arrow_values(out$chunks[[1]])$x, c(1, 2, 3))

  # None of them failed for good
  expect_true(dbIsValid(res))
  expect_equal(dbGetRowCount(res), 3)
  expect_identical(arrow_values(other$get_next())$x, c(4, 5))
  expect_null(stream$get_next())
})

test_that("a read on another thread fails at once while R's main thread uses the result", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "SELECT column1 AS x FROM (VALUES (1), ('a'), (3), (4))"
  )
  stream <- read_arrow_stream(res, 2)
  other <- read_arrow_stream(res, 2)

  # A handler of a warning of a call on R's main thread, which holds the result
  inner <- list()
  chunk <- withCallingHandlers(
    stream$get_next(),
    warning = function(w) {
      inner$same <<- stream_on_thread(stream, "get_next")
      inner$other <<- stream_on_thread(other, "get_next")
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_identical(inner$same$code, arrow_stream_error_codes()[["EBUSY"]])
  expect_identical(
    inner$same$message,
    "Can't read an Arrow stream while one of its calls is running, as from a warning handler or on another thread."
  )
  expect_identical(inner$other$code, arrow_stream_error_codes()[["EBUSY"]])
  expect_identical(
    inner$other$message,
    "Can't read an Arrow stream on another thread while its result is in use."
  )

  # Not for good
  out <- stream_on_thread(other, "get_next")
  expect_identical(arrow_values(out$chunks[[1]])$x, c(3, 4))
})

test_that("the warnings of a read on another thread reach R's main thread later", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'b'), (5, 5), (6, 'c')")
  converted <- "Column `x`: 1 value of type text converted to int64"

  # Before the next call of R on the result, once
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  stream <- read_arrow_stream(res, 2)
  out <- expect_warnings(stream_on_thread(stream, "read"))
  expect_identical(out$code, 0L)
  expect_identical(
    unlist(lapply(out$chunks, function(chunk) arrow_values(chunk)$x)),
    c(1, 0, 3, 0, 5, 0)
  )
  expect_warnings(dbHasCompleted(res), rep(converted, 3))
  expect_warnings(dbHasCompleted(res))
  dbClearResult(res)

  # A warning made an error raises them only once
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  stream <- read_arrow_stream(res, 2)
  expect_identical(stream_on_thread(stream, "get_next")$code, 0L)
  withr::with_options(
    list(warn = 2),
    expect_error(dbGetRowCount(res), converted, fixed = TRUE)
  )
  expect_warnings(expect_equal(dbGetRowCount(res), 2))
  expect_warnings(dbClearResult(res))

  # With the warnings of the next chunk on R's main thread,
  # and before dbClearResult()
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  stream <- read_arrow_stream(res, 2)
  expect_identical(stream_on_thread(stream, "get_next")$code, 0L)
  chunk <- expect_warnings(stream$get_next(), c(converted, converted))
  expect_identical(arrow_values(chunk)$x, c(3, 0))
  expect_identical(stream_on_thread(stream, "get_next")$code, 0L)
  expect_warnings(dbClearResult(res), converted)
})

test_that("R's main thread binds the next parameter set of a read on another thread", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  pending <- stream_error(
    "EBUSY",
    "Can't bind the next parameter set on a thread other than R's main thread. R's main thread can read on."
  )
  chunk_values <- function(out) {
    lapply(out$chunks, function(chunk) arrow_values(chunk)$x)
  }

  # Of dbBind(), whose values are R vectors
  res <- local_arrow_result(con, "SELECT ? AS x")
  dbBind(res, list(1:3))
  stream <- read_arrow_stream(res, 1)
  out <- stream_on_thread(stream, "read")
  expect_identical(paste0("[", out$code, "] ", out$message), pending)
  expect_identical(chunk_values(out), list(1))
  expect_identical(arrow_values(stream$get_next())$x, 2)
  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, 0L)
  expect_identical(chunk_values(out), list(3))
  dbClearResult(res)

  # Not those of an Arrow stream, see bind_arrow_stream(),
  # which the creation of the stream reads to its end, over several arrays
  res <- local_arrow_result(con, "SELECT $x AS x")
  bind_arrow_stream(
    res,
    nanoarrow::basic_array_stream(list(
      nanoarrow::as_nanoarrow_array(data.frame(x = c(1, 2))),
      nanoarrow::as_nanoarrow_array(data.frame(x = numeric())),
      nanoarrow::as_nanoarrow_array(data.frame(x = c(3, 4, 5)))
    ))
  )
  stream <- read_arrow_stream(res, 2)
  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, 0L)
  expect_identical(chunk_values(out), list(c(1, 2), c(3, 4), 5))
  expect_null(stream$get_next())
})

test_that("a read on another thread needs a connection with SQLite's mutex", {
  skip_if_not_installed("nanoarrow")
  # SQLITE_OPEN_NOMUTEX
  con <- local_arrow_con(flags = bitwOr(SQLITE_RWC, 0x00008000L))
  res <- local_arrow_result(con, "SELECT 1 AS x UNION ALL SELECT 2")
  stream <- read_arrow_stream(res, 1)

  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, arrow_stream_error_codes()[["EINVAL"]])
  expect_identical(
    out$message,
    "Can't read an Arrow stream on a thread other than R's main thread with an SQLite or a connection without its mutex."
  )
  # Not for good
  expect_identical(arrow_values(stream$get_next())$x, 1)
})

test_that("a handler of the warnings of a read on another thread may clear the result", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'b')")
  calls <- list(
    rowcount = function(res) dbGetRowCount(res),
    affected = function(res) dbGetRowsAffected(res),
    completed = function(res) dbHasCompleted(res),
    fetch = function(res) dbFetch(res),
    bind = function(res) dbBind(res, list()),
    colinfo = function(res) dbColumnInfo(res),
    chunk = function(res) fetch_arrow_chunk(res, 2L),
    stream = function(res) read_arrow_stream(res, 2),
    clear = function(res) dbClearResult(res)
  )
  for (call in names(calls)) {
    res <- dbSendQuery(con, "SELECT x FROM t ORDER BY id")
    stream <- read_arrow_stream(res, 2)
    expect_identical(stream_on_thread(stream, "get_next")$code, 0L)
    cleared <- 0
    value <- withCallingHandlers(
      tryCatch(calls[[call]](res), error = conditionMessage),
      warning = function(w) {
        cleared <<- cleared + 1
        dbClearResult(res)
        invokeRestart("muffleWarning")
      }
    )
    expect_identical(cleared, 1)
    expect_false(dbIsValid(res))
    if (call == "clear") {
      expect_true(value)
    } else {
      expect_identical(value, "Invalid result set")
    }
    stream$release()
  }
})

test_that("a stream released on another thread holds its result until R's main thread drops it", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  dbWriteTable(con, "t", data.frame(x = 1:3))
  dbDisconnect(con)
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))
  # For the streams and results of the calls below
  mem <- local_arrow_con()
  calls <- local_arrow_con()
  writes <- function() {
    tryCatch(
      dbExecute(other, "INSERT INTO t VALUES (0)") == 1,
      error = function(e) FALSE
    )
  }

  # The calls of RSQLite on R's main thread that drop the stream's share
  # of its result, which R has collected with its connection:
  # its statement, which holds a read lock, ends, and the database is closed.
  # `spare` is a stream and `spare_res` its result, made before the release.
  drops <- list(
    stream_call = function(spare, spare_res) {
      expect_identical(arrow_values(spare$get_next())$y, 1)
    },
    stream_creation = function(spare, spare_res) {
      read_arrow_stream(spare_res)$release()
    },
    result_call = function(spare, spare_res) {
      expect_false(dbHasCompleted(spare_res))
    },
    clear_result = function(spare, spare_res) {
      dbClearResult(spare_res)
    },
    send_query = function(spare, spare_res) {
      dbClearResult(dbSendQuery(calls, "SELECT 1 AS y"))
    },
    disconnect = function(spare, spare_res) {
      dbDisconnect(dbConnect(SQLite()))
    },
    finalizer = function(spare, spare_res) {
      dbSendQuery(dbConnect(SQLite()), "SELECT 1")
      gc()
    }
  )
  for (drop in names(drops)) {
    spare_res <- dbSendQuery(mem, "SELECT 1 AS y")
    spare <- read_arrow_stream(spare_res)
    # Disconnected, and collected with the result:
    # only the stream holds them, and the database stays open
    stream_con <- dbConnect(SQLite(), path)
    stream <- read_arrow_stream(
      dbSendQuery(stream_con, "SELECT x FROM t WHERE x > 0 ORDER BY x"),
      1
    )
    expect_warning(dbDisconnect(stream_con), "There are 1 result in use")
    rm(stream_con)
    gc()
    expect_identical(arrow_values(stream$get_next())$x, 1)
    expect_identical(stream_on_thread(stream, "release")$code, 0L)
    expect_error(stream$get_next(), "released")
    expect_identical(result_deferred_shares(), 1L)
    drops[[drop]](spare, spare_res)
    expect_identical(result_deferred_shares(), 0L)
    expect_true(writes())
    spare$release()
    if (dbIsValid(spare_res)) dbClearResult(spare_res)
  }

  # A write needs no other call: its query drops the share first
  stream <- read_arrow_stream(
    dbSendQuery(dbConnect(SQLite(), path), "SELECT x FROM t WHERE x > 0 ORDER BY x"),
    1
  )
  gc()
  expect_identical(arrow_values(stream$get_next())$x, 1)
  expect_identical(stream_on_thread(stream, "release")$code, 0L)
  expect_identical(result_deferred_shares(), 1L)
  expect_true(writes())
  expect_identical(result_deferred_shares(), 0L)
})

test_that("a jump out of an R busy handler leaves the connection to other threads", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  a <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(a))
  dbExecute(a, "CREATE TABLE t (x)")
  dbExecute(a, "INSERT INTO t VALUES (1), (2)")
  b <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(b))
  sqliteSetBusyHandler(b, function(n) {
    message("busy")
    1L
  })

  # The step under the handler fails, and the jump of the message goes on
  dbExecute(a, "BEGIN EXCLUSIVE")
  expect_identical(
    tryCatch(dbGetQuery(b, "SELECT * FROM t"), message = conditionMessage),
    "busy\n"
  )
  dbExecute(a, "COMMIT")

  # SQLite's mutex of the connection is free for a read on another thread
  res <- dbSendQuery(b, "SELECT x FROM t")
  withr::defer(dbClearResult(res))
  stream <- read_arrow_stream(res, 1)
  out <- stream_on_thread(stream, "read")
  expect_identical(out$code, 0L)
  expect_identical(
    unlist(lapply(out$chunks, function(chunk) arrow_values(chunk)$x)),
    c(1, 2)
  )
  stream$release()
})
