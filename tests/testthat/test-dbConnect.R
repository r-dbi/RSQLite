# Specific to RSQLite
test_that("can connect to memory database (#140)", {
  expect_true(
    dbDisconnect(dbConnect(SQLite(), ":memory:"))
  )
})

# Specific to RSQLite
test_that("invalid dbnames throw errors", {
  expect_error(dbConnect(SQLite(), dbname = 1:3))
  expect_error(dbConnect(SQLite(), dbname = c("a", "b")))
  expect_error(dbConnect(SQLite(), dbname = NA))
  expect_error(dbConnect(SQLite(), dbname = as.character(NA)))
})

# Specific to RSQLite
test_that("can get and set vfs values", {
  allowed <- switch(os(),
    osx = c("unix-posix", "unix-afp", "unix-flock", "unix-dotfile", "unix-none"),
    unix = c("unix-dotfile", "unix-none"),
    windows = character(0),
    character(0)
  )

  checkVfs <- function(v) {
    force(v)
    db <- dbConnect(SQLite(), vfs = v)
    on.exit(dbDisconnect(db))
    expect_equal(v, db@vfs)
  }
  for (v in allowed) checkVfs(v)
})

# Specific to RSQLite
test_that("a failed open keeps SQLite's message and later connections work (#826)", {
  path <- file.path(tempfile(), "missing", "db.sqlite")

  # The handle leak itself is not visible from R and was checked with valgrind.
  for (i in 1:3) {
    expect_error(
      dbConnect(SQLite(), path),
      "Could not connect to database:\nunable to open database file",
      fixed = TRUE
    )
  }

  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))
  expect_equal(dbGetQuery(con, "SELECT 1 AS a")$a, 1L)
})

test_that("forbidden operations throw errors", {
  tmpFile <- tempfile()
  on.exit(unlink(tmpFile))

  ## error if file does not exist
  expect_error(dbConnect(SQLite(), tmpFile, flags = SQLITE_RO), "unable to open")
  expect_error(dbConnect(SQLite(), tmpFile, flags = SQLITE_RW), "unable to open")

  dbrw <- dbConnect(SQLite(), tmpFile, flags = SQLITE_RWC)
  df <- data.frame(a = letters, b = runif(26L), stringsAsFactors = FALSE)
  expect_true(dbWriteTable(dbrw, "t1", df))
  dbDisconnect(dbrw)

  dbro <- dbConnect(SQLite(), dbname = tmpFile, flags = SQLITE_RO)
  expect_error(dbWriteTable(dbro, "t2", df), "readonly database")
  dbDisconnect(dbro)

  dbrw2 <- dbConnect(SQLite(), dbname = tmpFile, flags = SQLITE_RW)
  expect_true(dbWriteTable(dbrw2, "t2", df))
  dbDisconnect(dbrw2)
})

test_that("querying closed connection throws error", {
  db <- dbConnect(SQLite(), dbname = ":memory:")
  dbDisconnect(db)
  expect_error(
    dbGetQuery(db, "select * from foo"),
    "Invalid or closed connection",
    fixed = TRUE
  )
})

test_that("can connect to same db from multiple connections", {
  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)
  on.exit(dbDisconnect(con1), add = TRUE)

  dbWriteTable(con1, "airquality", airquality)
  expect_equal(dbReadTable(con2, "airquality"), airquality)
})

test_that("temporary tables are connection local", {
  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)
  on.exit(dbDisconnect(con1), add = TRUE)

  dbExecute(con1, "CREATE TEMPORARY TABLE temp (a TEXT)")
  expect_true(dbExistsTable(con1, "temp"))
  expect_false(dbExistsTable(con2, "temp"))
})

test_that("busy_handler", {
  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)
  on.exit(dbDisconnect(con1), add = TRUE)

  num <- NULL
  cb <- function(n) {
    num <<- n
    if (n >= 5) 0L else 1L
  }
  sqliteSetBusyHandler(con2, cb)

  dbExecute(con1, "BEGIN IMMEDIATE")
  expect_error(dbExecute(con2, "BEGIN IMMEDIATE"), "database is locked")
  expect_equal(num, 5L)
})

test_that("a busy handler whose value isn't a number fails the call (#941)", {
  dbfile <- withr::local_tempfile(fileext = ".sqlite")
  con1 <- dbConnect(SQLite(), dbfile)
  withr::defer(dbDisconnect(con1))
  con2 <- dbConnect(SQLite(), dbfile)
  withr::defer(dbDisconnect(con2))
  dbExecute(con1, "CREATE TABLE t (x)")
  sqliteSetBusyHandler(con2, function(n) "not a number")

  dbExecute(con1, "BEGIN EXCLUSIVE")
  expect_error(
    dbGetQuery(con2, "SELECT * FROM t"),
    "A busy handler must return a single number or logical that isn't NA.",
    fixed = TRUE
  )
  dbExecute(con1, "COMMIT")
  # The connection works on
  expect_identical(nrow(dbGetQuery(con2, "SELECT * FROM t")), 0L)
})

test_that("a condition that leaves a busy handler reaches R after SQLite (#941)", {
  dbfile <- withr::local_tempfile(fileext = ".sqlite")
  con1 <- dbConnect(SQLite(), dbfile)
  withr::defer(dbDisconnect(con1))
  con2 <- dbConnect(SQLite(), dbfile)
  withr::defer(dbDisconnect(con2))
  con3 <- dbConnect(SQLite(), dbfile)
  withr::defer(dbDisconnect(con3))
  dbExecute(con1, "CREATE TABLE t (x)")
  # The schema is read, so that the handler runs in the step,
  # not in preparing the statement
  expect_identical(nrow(dbGetQuery(con2, "SELECT * FROM t")), 0L)
  calls <- 0
  handler <- function(n) {
    calls <<- calls + 1
    message("busy")
    1L
  }
  sqliteSetBusyHandler(con2, handler)
  sqliteSetBusyHandler(con3, handler)

  dbExecute(con1, "BEGIN EXCLUSIVE")
  for (i in 1:2) {
    expect_identical(
      tryCatch(dbGetQuery(con2, "SELECT * FROM t"), message = conditionMessage),
      "busy\n"
    )
    # Each wait calls the handler again
    expect_equal(calls, i)
  }
  # In preparing a statement, which reads the schema first
  expect_identical(
    tryCatch(dbSendQuery(con3, "SELECT * FROM t"), message = conditionMessage),
    "busy\n"
  )
  expect_identical(calls, 3)
  dbExecute(con1, "COMMIT")
  expect_identical(nrow(dbGetQuery(con2, "SELECT * FROM t")), 0L)
  expect_identical(nrow(dbGetQuery(con3, "SELECT * FROM t")), 0L)
})

test_that("error in busy handler", {
  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)
  on.exit(dbDisconnect(con1), add = TRUE)

  cb <- function(n) stop("oops")
  sqliteSetBusyHandler(con2, cb)

  dbExecute(con1, "BEGIN IMMEDIATE")
  expect_error(
    expect_message(
      dbExecute(con2, "BEGIN IMMEDIATE"),
      "Busy callback failed, aborting.*oops"
    ),
    "database is locked"
  )

  # con1 is still fine of course
  dbWriteTable(con1, "mtcars", mtcars)
  dbExecute(con1, "COMMIT")

  # but con2 is fine as well
  dbExecute(con2, "BEGIN IMMEDIATE")
  expect_silent(dbGetQuery(con2, "SELECT * FROM mtcars"))
  dbExecute(con2, "COMMIT")
})

test_that("interrupt in busy handler", {
  skip_on_cran()
  skip_if(getRversion() < "4.0")

  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con1), add = TRUE)

  # This test makes use of the installed package!
  session <- callr::r_session$new()
  session$run(args = list(dbfile = dbfile), function(dbfile) {
    .GlobalEnv$con2 <- DBI::dbConnect(RSQLite::SQLite(), dbfile)

    cb <- function(n) {
      message(n)
      Sys.sleep(10)
      1L
    }
    RSQLite::sqliteSetBusyHandler(.GlobalEnv$con2, cb)
  })

  dbExecute(con1, "BEGIN IMMEDIATE")

  expect_equal(session$get_state(), "idle")

  session$call(function() {
    tryCatch(
      DBI::dbExecute(.GlobalEnv$con2, "BEGIN IMMEDIATE"),
      error = function(e) {
        writeLines("caught error")
      }
    )
    writeLines("done")
  })

  expect_equal(session$poll_process(200), "timeout")
  expect_equal(session$get_state(), "busy")

  expect_true(session$interrupt())

  expect_equal(session$poll_process(2000), "ready")
  out <- session$read()
  expect_equal(out$code, 200)
  expect_equal(gsub("\r", "", out$stdout), "caught error\ndone\n")
  expect_equal(session$get_state(), "idle")

  # con1 is still fine of course
  dbWriteTable(con1, "trees", trees)
  dbExecute(con1, "COMMIT")

  # but con2 is fine as well
  trees_out <- expect_silent(session$run(function() {
    DBI::dbExecute(.GlobalEnv$con2, "BEGIN IMMEDIATE")
    out <- DBI::dbGetQuery(.GlobalEnv$con2, "SELECT * FROM trees")
    DBI::dbExecute(.GlobalEnv$con2, "COMMIT")
    out
  }))

  expect_equal(trees, trees_out)
})

test_that("busy_handler timeout", {
  skip_on_cran()

  dbfile <- tempfile()
  con1 <- dbConnect(SQLite(), dbfile)
  con2 <- dbConnect(RSQLite::SQLite(), dbfile)
  on.exit(dbDisconnect(con1), add = TRUE)
  on.exit(dbDisconnect(con2), add = TRUE)

  sqliteSetBusyHandler(con2, 200L)
  dbExecute(con1, "BEGIN IMMEDIATE")

  {
    # {} is to not mess up the timing when copy-pasting this interactively
    tic <- Sys.time()
    err <- tryCatch(dbExecute(con2, "BEGIN IMMEDIATE"), error = identity)
    time <- Sys.time() - tic
  }

  expect_match(conditionMessage(err), "database is locked")
  expect_true(time >= as.difftime(0.2, units = "secs"))
  if (grepl("^darwin", R.Version()$os)) {
    timeout <- 3
  } else {
    timeout <- 1
  }
  expect_true(time <  as.difftime(timeout, units = "secs"))
})

test_that("internal connection functions refuse a pointer that isn't a connection's (#938)", {
  skip_unless_callr_loads_tested_rsqlite()

  # Before #938, these read a result's memory as a connection's,
  # and crashed R for a pointer that holds NULL
  out <- callr::r(function() {
    ns <- asNamespace("RSQLite")
    path <- tempfile()
    writeLines("1", path)
    calls <- function(ptr, con_ptr) {
      msg <- function(code) {
        tryCatch(code, error = conditionMessage, warning = conditionMessage)
      }
      list(
        valid = msg(ns$connection_valid(ptr)),
        release = msg(ns$connection_release(ptr)),
        in_transaction = msg(ns$connection_in_transaction(ptr)),
        limit_length = msg(ns$connection_limit_length(ptr, -1L)),
        copy_from = msg(ns$connection_copy_database(ptr, con_ptr)),
        copy_to = msg(ns$connection_copy_database(con_ptr, ptr)),
        import_file = msg(ns$connection_import_file(ptr, "t", path, ",", "\n", 0L)),
        busy_handler = msg(ns$set_busy_handler(ptr, 10L)),
        extension_load = msg(ns$extension_load(ptr, "none", "none")),
        result_create = msg(ns$result_create(ptr, "SELECT 1", FALSE))
      )
    }

    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    res <- DBI::dbSendQuery(con, "SELECT 1")
    result <- calls(res@ptr, con@ptr)
    valid <- c(con = DBI::dbIsValid(con), res = DBI::dbIsValid(res))
    DBI::dbClearResult(res)
    DBI::dbDisconnect(con)

    con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    null <- calls(new("externalptr"), con@ptr)
    DBI::dbDisconnect(con)
    list(result = result, valid = valid, null = null)
  })

  for (call in names(out$result)) {
    expect_match(out$result[[call]], "Invalid connection", info = call)
  }
  expect_equal(out$valid, c(con = TRUE, res = TRUE))

  # As in dbIsValid() and dbDisconnect() for a closed connection
  expect_false(out$null$valid)
  expect_equal(out$null$release, "Already disconnected")
  for (call in setdiff(names(out$null), c("valid", "release"))) {
    expect_match(out$null[[call]], "Invalid or closed connection", info = call)
  }
})

test_that("a connection saved and restored is closed", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))

  restored <- unserialize(serialize(con, NULL))
  expect_false(dbIsValid(restored))
  expect_warning(expect_true(dbDisconnect(restored)), "Already disconnected")
  expect_error(dbGetQuery(restored, "SELECT 1"), "Invalid or closed connection")
  expect_error(sqliteSetBusyHandler(restored, 10L), "Invalid or closed connection")
  expect_true(dbIsValid(con))
})

test_that("an untagged pointer that holds NULL is a closed connection", {
  # As in a connection object made with new(),
  # or saved by an RSQLite that didn't tag its connections
  con <- new("SQLiteConnection")
  expect_false(dbIsValid(con))
  expect_warning(expect_true(dbDisconnect(con)), "Already disconnected")
  expect_error(dbGetQuery(con, "SELECT 1"), "Invalid or closed connection")

  untagged <- new("SQLiteConnection", ptr = new("externalptr"))
  restored <- unserialize(serialize(untagged, NULL))
  expect_false(dbIsValid(restored))
  expect_warning(expect_true(dbDisconnect(restored)), "Already disconnected")
  expect_error(dbGetQuery(restored, "SELECT 1"), "Invalid or closed connection")
  expect_error(sqliteIsTransacting(restored), "Invalid or closed connection")
})

test_that("initExtension() fails for a closed connection", {
  con <- dbConnect(SQLite(), ":memory:")
  dbDisconnect(con)
  expect_error(initExtension(con, "math"), "Invalid or closed connection")
})
