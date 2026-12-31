# The internal read_arrow_stream(): a nanoarrow_array_stream over a result
# that fetches its chunks lazily, as fetch_arrow_chunk_warn() fetches them,
# see src/SqliteArrowStream.cpp.

test_that("the schema comes before the first chunk and agrees with the chunks", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "SELECT column1 AS x, column2 AS y FROM",
    "(VALUES (1, 'a'), (2.5, 'b'), (3, NULL))"
  )
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)

  # The real in the first chunk makes `x` double
  schema <- stream$get_schema()
  expect_identical(schema_formats(schema), c(x = "g", y = "u"))
  expect_equal(dbGetRowCount(res), 0L)
  expect_false(dbHasCompleted(res))

  chunks <- list(stream$get_next(), stream$get_next())
  expect_null(stream$get_next())
  for (chunk in chunks) {
    expect_valid_chunk(chunk)
    expect_identical(
      schema_formats(nanoarrow::infer_nanoarrow_schema(chunk)),
      schema_formats(schema)
    )
  }
  expect_identical(chunk_lengths(chunks), c(2, 1))
  # Still readable once the stream has ended
  expect_identical(stream$get_schema()$children$x$format, "g")
})

test_that("a stream hands out all rows in order across its chunks", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:10, b = letters[1:10]))
  sql <- "SELECT a, b FROM t ORDER BY a"
  expected <- dbGetQuery(con, sql)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 3)

  values <- list()
  rows <- numeric()
  while (!is.null(chunk <- stream$get_next())) {
    expect_valid_chunk(chunk)
    values[[length(values) + 1]] <- arrow_values(chunk)
    rows <- c(rows, dbGetRowCount(res))
  }
  expect_equal(as_double_columns(do.call(rbind, values)), as_double_columns(expected))
  expect_equal(rows, c(3, 6, 9, 10))
  expect_true(dbHasCompleted(res))
  # The stream stays ended
  expect_null(stream$get_next())

  # As nanoarrow converts it
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  values <- nanoarrow::convert_array_stream(
    read_arrow_stream(res, 4),
    data.frame(a = double(), b = character())
  )
  expect_equal(as_double_columns(values), as_double_columns(expected))
})

test_that("a stream of a result without rows has a schema but no chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a INTEGER, b TEXT)")

  res <- local_arrow_result(con, "SELECT a, b FROM t")
  stream <- read_arrow_stream(res)
  expect_identical(
    schema_formats(stream$get_schema()),
    c(a = "l", b = "u")
  )
  expect_null(stream$get_next())
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)

  # Also without get_schema() first
  dbClearResult(res)
  res <- local_arrow_result(con, "SELECT a, b FROM t")
  stream <- read_arrow_stream(res)
  expect_null(stream$get_next())
  expect_identical(stream$get_schema()$children$a$format, "l")
})

test_that("a stream on a result read to the end has no chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS x")
  expect_equal(fetch_arrow_chunk(res)$length, 1L)
  expect_true(dbHasCompleted(res))

  stream <- read_arrow_stream(res)
  expect_identical(stream$get_schema()$children$x$format, "l")
  expect_null(stream$get_next())
})

test_that("a stream warns about the values of each chunk it hands out", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 'a'), (3, 3), (4, 'b')")
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  stream <- read_arrow_stream(res, 2)
  converted <- "Column `x`: 1 value of type text converted to int64"

  # Not before the chunk is handed out
  expect_warnings(stream$get_schema())
  chunk <- expect_warnings(stream$get_next(), converted)
  expect_identical(arrow_values(chunk)$x, c(1, 0))

  # A warning made an error leaves the chunk for the next call,
  # which hands it out without warning again
  withr::with_options(
    list(warn = 2),
    expect_error(stream$get_next(), converted, fixed = TRUE)
  )
  expect_equal(dbGetRowCount(res), 2L)
  chunk <- expect_warnings(stream$get_next())
  expect_identical(arrow_values(chunk)$x, c(3, 0))
  expect_null(stream$get_next())
  expect_equal(dbGetRowCount(res), 4L)

  # Also when nanoarrow pulls the chunks
  dbClearResult(res)
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  values <- expect_warnings(
    nanoarrow::convert_array_stream(
      read_arrow_stream(res, 2),
      data.frame(x = double())
    ),
    c(converted, converted)
  )
  expect_identical(values$x, c(1, 0, 3, 0))
})

test_that("a stream refuses to be read from a handler of its own warnings", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "SELECT column1 AS x FROM (VALUES (1), ('a'), (3))"
  )
  stream <- read_arrow_stream(res, 2)

  inner <- NULL
  chunk <- withCallingHandlers(
    stream$get_next(),
    warning = function(w) {
      inner <<- tryCatch(stream$get_next(), error = conditionMessage)
      invokeRestart("muffleWarning")
    }
  )
  expect_match(inner, "while one of its calls is running", fixed = TRUE)
  # The chunks stay in order
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_identical(arrow_values(stream$get_next())$x, 3)
  expect_null(stream$get_next())
})

test_that("an error of SQLite in the middle of a stream comes through get_next()", {
  skip_if_not_installed("nanoarrow")
  con <- local_json_error_at_5()
  sql <- "SELECT id, length(json(v)) AS j FROM t1"

  # Row 5 fails: the chunk of rows 4 to 6 fails
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 3)
  expect_identical(arrow_values(stream$get_next())$id, c(1, 2, 3))
  expect_error(stream$get_next(), "malformed JSON")
  # The rows after the failure can't be read, see the next test
  expect_false(dbHasCompleted(res))

  # The failure of the step after a full chunk comes with the next one
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)
  expect_identical(arrow_values(stream$get_next())$id, c(1, 2))
  expect_identical(arrow_values(stream$get_next())$id, c(3, 4))
  expect_error(stream$get_next(), "malformed JSON")

  # Also when nanoarrow pulls the chunks
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  expect_error(
    nanoarrow::convert_array_stream(read_arrow_stream(res, 2)),
    "malformed JSON"
  )
})

test_that("a failure of a stream is final", {
  skip_if_not_installed("nanoarrow")
  con <- local_json_error_at_5()
  sql <- "SELECT id, length(json(v)) AS j FROM t1"
  # The error code and the message of get_last_error(), as nanoarrow reports them
  failed <- stream_error("EIO", "malformed JSON")

  # Not the end of a complete stream: every later call fails the same way
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 3)
  expect_identical(arrow_values(stream$get_next())$id, c(1, 2, 3))
  for (i in 1:3) {
    expect_error(stream$get_next(), failed, fixed = TRUE)
  }
  expect_false(dbHasCompleted(res))
  # The schema read before stays readable
  expect_identical(stream$get_schema()$children$id$format, "l")

  # A failure while the schema is read fails get_schema() too
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 5)
  for (i in 1:3) {
    expect_error(stream$get_schema(), failed, fixed = TRUE)
    expect_error(stream$get_next(), failed, fixed = TRUE)
    expect_error(nanoarrow::convert_array_stream(stream), failed, fixed = TRUE)
  }

  # Also once the result is cleared
  dbClearResult(res)
  expect_error(stream$get_next(), failed, fixed = TRUE)

  # A cleared result fails the stream with EINVAL
  res <- local_arrow_result(con, "SELECT 1 AS x")
  stream <- read_arrow_stream(res)
  dbClearResult(res)
  for (i in 1:3) {
    expect_error(
      stream$get_next(),
      stream_error("EINVAL", "Can't read an Arrow stream after its result has been cleared."),
      fixed = TRUE
    )
  }
})

test_that("a condition that leaves the warnings keeps the chunk for the next call", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'), (3), (4))"
  converted <- "Column `x`: 1 value of type text converted to int64"

  # A warning made an error: the call fails with EAGAIN,
  # and the next one hands out the chunk without warning again
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)
  withr::with_options(
    list(warn = 2),
    expect_error(
      stream$get_next(),
      stream_error("EAGAIN", paste("(converted from warning)", converted)),
      fixed = TRUE
    )
  )
  chunk <- expect_warnings(stream$get_next())
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_identical(arrow_values(stream$get_next())$x, c(3, 4))
  expect_null(stream$get_next())

  # A handler that exits doesn't run: the stream fails instead,
  # since its callback must return
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)
  expect_error(
    tryCatch(stream$get_next(), warning = function(w) "exited"),
    stream_error("EAGAIN", converted),
    fixed = TRUE
  )
  expect_identical(arrow_values(stream$get_next())$x, c(1, 0))
  expect_identical(arrow_values(stream$get_next())$x, c(3, 4))
  expect_null(stream$get_next())
})

test_that("a condition that leaves the warnings keeps the chunk while nanoarrow converts", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'), (3), (4), (5))"
  converted <- "Column `x`: 1 value of type text converted to int64"
  ptype <- data.frame(x = double())

  # A warning made an error
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)
  withr::with_options(
    list(warn = 2),
    expect_error(
      nanoarrow::convert_array_stream(stream, ptype),
      stream_convert_error("EAGAIN", paste("(converted from warning)", converted)),
      fixed = TRUE
    )
  )
  # The kept chunk isn't counted as fetched
  expect_equal(dbGetRowCount(res), 0L)
  values <- expect_warnings(nanoarrow::convert_array_stream(stream, ptype))
  expect_identical(values$x, c(1, 0, 3, 4, 5))

  # A handler that exits
  dbClearResult(res)
  res <- local_arrow_result(con, sql)
  stream <- read_arrow_stream(res, 2)
  expect_error(
    tryCatch(
      nanoarrow::convert_array_stream(stream, ptype),
      warning = function(w) "exited"
    ),
    stream_convert_error("EAGAIN", converted),
    fixed = TRUE
  )
  values <- expect_warnings(nanoarrow::convert_array_stream(stream, ptype))
  expect_identical(values$x, c(1, 0, 3, 4, 5))
})

test_that("a handler that clears or rebinds the result and exits fails the stream", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'), (3)) WHERE ? = 1"
  # Each pass clears its result when it exits
  check <- function(action) {
    res <- dbSendQuery(con, sql, params = list(1))
    withr::defer(if (dbIsValid(res)) dbClearResult(res))
    stream <- read_arrow_stream(res, 2)
    expected <- if (action == "clear") {
      "Can't read an Arrow stream after its result has been cleared."
    } else {
      "Can't read an Arrow stream after its result has been bound to new parameters."
    }
    # Final with EINVAL, rather than EAGAIN with the warning's message
    for (i in 1:2) {
      expect_error(
        withRestarts(
          withCallingHandlers(
            stream$get_next(),
            warning = function(w) {
              if (action == "clear") dbClearResult(res) else dbBind(res, list(1))
              invokeRestart("exit")
            }
          ),
          exit = function() "exited"
        ),
        stream_error("EINVAL", expected),
        fixed = TRUE,
        info = action
      )
    }
  }
  check("clear")
  check("bind")
})

test_that("an error of SQLite fails every later Arrow fetch of the execution", {
  skip_if_not_installed("nanoarrow")
  con <- local_json_error_at_5()
  res <- local_arrow_result(con, "SELECT id, length(json(v)) AS j FROM t1")
  failed <- stream_error("EIO", "malformed JSON")

  stream <- read_arrow_stream(res, 3)
  other <- read_arrow_stream(res, 3)
  expect_identical(arrow_values(stream$get_next())$id, c(1, 2, 3))
  expect_error(stream$get_next(), failed, fixed = TRUE)
  # The rows of the failed fetch are lost, and the rest can't be read:
  # the result isn't complete, and no read ends as if it were
  expect_false(dbHasCompleted(res))
  expect_error(other$get_next(), failed, fixed = TRUE)
  expect_error(read_arrow_stream(res)$get_next(), failed, fixed = TRUE)
  expect_error(
    fetch_arrow_chunk(res),
    "malformed JSON",
    class = "RSQLite_error"
  )
  expect_false(dbHasCompleted(res))
})

test_that("an R error while a fetch checks for interrupts fails its Arrow fetches", {
  skip_on_cran()
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    paste(
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1e9)",
      "SELECT x FROM c"
    )
  )
  stream <- read_arrow_stream(res, -1)
  # R raises the error of the limit as it processes events,
  # which the fetch does when it checks for interrupts
  withr::defer(setTimeLimit())
  setTimeLimit(elapsed = 0.2, transient = TRUE)
  message <- tryCatch(stream$get_next(), error = conditionMessage)
  setTimeLimit()
  # With EIO and the condition's message, rather than as an interrupt
  expect_match(message, stream_error("EIO", ""), fixed = TRUE)
  expect_match(message, "time limit", fixed = TRUE)
  expect_false(dbHasCompleted(res))
  expect_error(read_arrow_stream(res)$get_next(), "time limit", fixed = TRUE)
})

test_that("an interrupt of a fetch fails every later Arrow fetch of the execution", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:10))
  res <- dbSendQuery(con, "SELECT a FROM t WHERE a <= ? ORDER BY a", params = list(10L))
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  message <- "An interrupt has ended the Arrow fetches of this result."
  interrupted <- stream_error("EINTR", message)

  stream <- read_arrow_stream(res, 4)
  other <- read_arrow_stream(res, 4)
  expect_identical(arrow_values(stream$get_next())$a, c(1, 2, 3, 4))
  # The interrupt after the second row of the next fetch loses its rows
  result_set_interrupt_after_rows(res@ptr, 2)
  for (i in 1:2) {
    expect_error(stream$get_next(), interrupted, fixed = TRUE)
  }
  # The rows left can't be read: the result isn't complete
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)

  # The other stream, a new stream and a chunk fetch fail too,
  # rather than end as if the rows were complete
  expect_error(other$get_next(), interrupted, fixed = TRUE)
  expect_error(read_arrow_stream(res)$get_next(), interrupted, fixed = TRUE)
  expect_error(fetch_arrow_chunk(res), message, fixed = TRUE)
  expect_false(dbHasCompleted(res))

  # Until a bind starts a new execution, which disarms the simulated interrupt
  result_set_interrupt_after_rows(res@ptr, 1)
  dbBind(res, list(3L))
  values <- nanoarrow::convert_array_stream(
    read_arrow_stream(res, 2),
    data.frame(a = double())
  )
  expect_identical(values$a, c(1, 2, 3))
  expect_true(dbHasCompleted(res))
})

test_that("an interrupt of a bind is an interrupt also for a result claimed for Arrow", {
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
    # Each parameter set counts to 100 and returns no row,
    # so that the bind takes minutes
    .GlobalEnv$res <- DBI::dbSendQuery(
      .GlobalEnv$con,
      "SELECT ?1 WHERE ?1 + 0 * (
         SELECT count(*) FROM (
           WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 100)
           SELECT i FROM c
         )
       ) < 0"
    )
    DBI::dbBind(.GlobalEnv$res, list(1))
    # Claims the result for Arrow fetches
    RSQLite:::read_arrow_stream(.GlobalEnv$res)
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
        interrupt = function(e) writeLines("interrupted"),
        error = function(e) writeLines(conditionMessage(e))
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
  # Not an error that says it ended the Arrow fetches
  expect_equal(gsub("\r", "", out$stdout), "interrupted\ndone\n")
})

test_that("an interrupt of a fetch from a warning handler fails the stream that warned", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "SELECT column1 AS x FROM (VALUES (1), ('a'), (3), (4), (5))"
  )
  message <- "An interrupt has ended the Arrow fetches of this result."
  first <- read_arrow_stream(res, 2)
  second <- read_arrow_stream(res, 2)

  # The handler of the first stream's warning reads the second one,
  # whose fetch is interrupted
  inner <- NULL
  chunk <- withCallingHandlers(
    first$get_next(),
    warning = function(w) {
      result_set_interrupt_after_rows(res@ptr, 1)
      inner <<- tryCatch(second$get_next(), error = conditionMessage)
      invokeRestart("muffleWarning")
    }
  )
  expect_match(inner, stream_error("EINTR", message), fixed = TRUE)
  expect_identical(arrow_values(chunk)$x, c(1, 0))
  expect_error(first$get_next(), stream_error("EINTR", message), fixed = TRUE)
  expect_false(dbHasCompleted(res))
})

test_that("a stream can be released from a handler of its own warning", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT column1 AS x FROM (VALUES (1), ('a'), (3))"
  for (drop in c(FALSE, TRUE)) {
    # Not registered with the connection, so that R can free it
    res <- new(
      "SQLiteResult",
      sql = sql,
      ptr = result_create(con@ptr, sql, FALSE),
      conn = con,
      bigint = con@bigint
    )
    stream <- read_arrow_stream(res, 2)
    env <- environment()
    # The running call goes on with its state and the result,
    # which R may free meanwhile,
    # and nanoarrow fails when it asks the released stream for the schema
    expect_error(
      withCallingHandlers(
        stream$get_next(),
        warning = function(w) {
          stream$release()
          if (drop) {
            rm("res", envir = env)
          }
          gc()
          invokeRestart("muffleWarning")
        }
      ),
      "already been released",
      info = drop
    )
    expect_error(stream$get_next(), "already been released", info = drop)
    if (!drop) {
      expect_equal(dbGetRowCount(res), 2L)
      dbClearResult(res)
    }
    gc()
  }
})

test_that("a stream released from a handler fails its later callbacks", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # The warning comes with the second chunk,
  # and nanoarrow asks the released stream for a third one
  res <- local_arrow_result(
    con,
    "SELECT column1 AS x FROM (VALUES (1), (2), ('a'), (4), (5))"
  )
  stream <- read_arrow_stream(res, 2)
  expect_error(
    withCallingHandlers(
      nanoarrow::convert_array_stream(stream),
      warning = function(w) {
        stream$release()
        invokeRestart("muffleWarning")
      }
    ),
    stream_convert_error("EINVAL", "Can't read an Arrow stream after it has been released."),
    fixed = TRUE
  )
  # The rest stays with the result
  expect_identical(arrow_values(fetch_arrow_chunk(res))$x, 5)
})

test_that("a stream released before its end leaves the rest to the result", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:5))

  res <- local_arrow_result(con, "SELECT a FROM t ORDER BY a")
  stream <- read_arrow_stream(res, 2)
  expect_identical(arrow_values(stream$get_next())$a, c(1, 2))
  stream$release()
  expect_error(stream$get_next(), "released")
  expect_identical(arrow_values(fetch_arrow_chunk(res))$a, c(3, 4, 5))
  expect_true(dbHasCompleted(res))

  # The first chunk, read for the schema, stays with the result
  dbClearResult(res)
  res <- local_arrow_result(con, "SELECT a FROM t ORDER BY a")
  stream <- read_arrow_stream(res, 2)
  stream$get_schema()
  stream$release()
  expect_equal(dbGetRowCount(res), 0L)
  expect_identical(arrow_values(fetch_arrow_chunk(res, 3))$a, c(1, 2))
  expect_identical(arrow_values(fetch_arrow_chunk(res, 3))$a, c(3, 4, 5))

  # A new stream goes on where the released one stopped
  dbClearResult(res)
  res <- local_arrow_result(con, "SELECT a FROM t ORDER BY a")
  stream <- read_arrow_stream(res, 2)
  expect_identical(arrow_values(stream$get_next())$a, c(1, 2))
  stream$release()
  stream <- read_arrow_stream(res, 2)
  values <- nanoarrow::convert_array_stream(stream, data.frame(a = double()))
  expect_identical(values$a, c(3, 4, 5))
})

test_that("a stream fails once its result is bound to new parameters", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT ? AS x UNION ALL SELECT 2")
  expect_error(read_arrow_stream(res), "needs to be bound")

  dbBind(res, list(1L))
  stream <- read_arrow_stream(res, 1)
  expect_identical(arrow_values(stream$get_next())$x, 1)

  dbBind(res, list(3L))
  expect_error(stream$get_next(), "after its result has been bound")
  expect_error(stream$get_next(), "after its result has been bound")
  # The schema read before stays readable
  expect_identical(stream$get_schema()$children$x$format, "l")

  # A new stream reads the new execution
  values <- nanoarrow::convert_array_stream(
    read_arrow_stream(res, 1),
    data.frame(x = double())
  )
  expect_identical(values$x, c(3, 2))

  # Also before a row was read
  stream <- read_arrow_stream(res)
  dbBind(res, list(4L))
  expect_error(stream$get_schema(), "after its result has been bound")
})

test_that("a stream fails once its result is cleared", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- dbSendQuery(con, "SELECT 1 AS x UNION ALL SELECT 2")
  stream <- read_arrow_stream(res, 1)
  expect_identical(arrow_values(stream$get_next())$x, 1)

  dbClearResult(res)
  expect_error(stream$get_next(), "after its result has been cleared")
  # The schema read before stays readable
  expect_identical(stream$get_schema()$children$x$format, "l")

  # Also before a row was read
  res <- dbSendQuery(con, "SELECT 1 AS x")
  stream <- read_arrow_stream(res)
  dbClearResult(res)
  expect_error(stream$get_schema(), "after its result has been cleared")
  expect_error(stream$get_next(), "after its result has been cleared")
  stream$release()
})

test_that("a result is fetched either as data frames or as an Arrow stream", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()

  # A stream claims the result before it reads a row
  res <- local_arrow_result(con, "SELECT 1 AS x")
  stream <- read_arrow_stream(res)
  expect_error(dbFetch(res), class = "RSQLite_error_fetch_kind")
  expect_identical(arrow_values(stream$get_next())$x, 1)

  dbClearResult(res)
  res <- local_arrow_result(con, "SELECT 1 AS x")
  dbFetch(res, 1)
  expect_error(read_arrow_stream(res), class = "RSQLite_error_fetch_kind")
})

test_that("read_arrow_stream() checks `n`", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS x")
  for (n in list(0, -2, 1.5, NA, "1", c(1, 2), 2^31)) {
    expect_error(read_arrow_stream(res, n), "`n` must be", info = format(n))
  }
  values <- nanoarrow::convert_array_stream(
    read_arrow_stream(res, -1),
    data.frame(x = double())
  )
  expect_identical(values$x, 1)
})
