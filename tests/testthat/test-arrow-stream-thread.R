# The Arrow stream of read_arrow_stream() on a thread other than R's main thread,
# as arrow's scanner or Acero read it, see src/SqliteArrowStream.cpp:
# its calls fail there, and a release waits for R's main thread

test_that("a stream fails on another thread and reads on from R's main thread", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "SELECT 1 AS x UNION ALL SELECT 2 UNION ALL SELECT 3"
  )
  stream <- read_arrow_stream(res, 2)
  refused <- list(
    code = arrow_stream_error_codes()[["EINVAL"]],
    message = "Can't read an Arrow stream of RSQLite on a thread other than R's main thread."
  )

  # Before the first call, which reads no row there
  expect_identical(result_arrow_stream_on_thread(stream, "get_schema"), refused)
  expect_identical(result_arrow_stream_on_thread(stream, "get_next"), refused)
  expect_identical(stream$get_schema()$children$x$format, "l")

  # Between the calls on R's main thread, and once the stream has ended
  expect_identical(result_arrow_stream_on_thread(stream, "get_schema"), refused)
  expect_identical(arrow_values(stream$get_next())$x, c(1, 2))
  expect_identical(result_arrow_stream_on_thread(stream, "get_next"), refused)
  expect_identical(arrow_values(stream$get_next())$x, 3)
  expect_null(stream$get_next())
  expect_identical(result_arrow_stream_on_thread(stream, "get_next"), refused)
  expect_identical(stream$get_schema()$children$x$format, "l")
  stream$release()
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
  envir <- environment()
  mem <- local_arrow_con()
  calls <- local_arrow_con()
  writes <- function() {
    tryCatch(
      dbExecute(other, "INSERT INTO t VALUES (0)") == 1,
      error = function(e) FALSE
    )
  }

  # The calls of RSQLite on R's main thread that drop the stream's result,
  # which R has collected with its connection:
  # its statement, which holds a read lock, ends, and the database is closed
  drops <- list(
    stream_call = function(spare) {
      expect_identical(arrow_values(spare$get_next())$y, 1)
    },
    stream_creation = function(spare) {
      res <- local_arrow_result(local_arrow_con(envir = envir), "SELECT 1 AS y", envir)
      read_arrow_stream(res)$release()
    },
    clear_result = function(spare) {
      dbClearResult(dbSendQuery(calls, "SELECT 1 AS y"))
    },
    disconnect = function(spare) {
      dbDisconnect(dbConnect(SQLite()))
    }
  )
  for (drop in names(drops)) {
    spare_res <- dbSendQuery(mem, "SELECT 1 AS y")
    spare <- read_arrow_stream(spare_res)
    stream <- read_arrow_stream(
      dbSendQuery(dbConnect(SQLite(), path), "SELECT x FROM t WHERE x > 0 ORDER BY x"),
      1
    )
    gc()
    expect_identical(arrow_values(stream$get_next())$x, 1)
    expect_false(writes())
    expect_identical(
      result_arrow_stream_on_thread(stream, "release"),
      list(code = 0L, message = NA_character_)
    )
    expect_error(stream$get_next(), "released")
    expect_false(writes())
    drops[[drop]](spare)
    expect_true(writes())
    spare$release()
    dbClearResult(spare_res)
  }
})
