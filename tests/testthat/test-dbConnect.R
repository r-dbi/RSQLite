os <- function() {
  ostype <- .Platform[["OS.type"]]
  if (ostype == "windows") {
    return("windows")
  }
  if (grepl("darwin", R.Version()$os)) {
    return("osx")
  }
  ostype
}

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

test_that("busy_handler NULL fails immediately (#968)", {
  skip_on_cran()

  # A regression aborts R, so the busy events run in a subprocess.
  # This test makes use of the installed package!
  out <- callr::r(function() {
    dbfile <- tempfile()
    con1 <- DBI::dbConnect(RSQLite::SQLite(), dbfile)
    con2 <- DBI::dbConnect(RSQLite::SQLite(), dbfile)
    on.exit(DBI::dbDisconnect(con2), add = TRUE)
    on.exit(DBI::dbDisconnect(con1), add = TRUE)

    DBI::dbExecute(con1, "BEGIN IMMEDIATE")
    try_begin <- function() {
      tic <- Sys.time()
      msg <- tryCatch(
        DBI::dbExecute(con2, "BEGIN IMMEDIATE"),
        error = conditionMessage
      )
      list(msg = msg, time = as.numeric(Sys.time() - tic, units = "secs"))
    }

    RSQLite::sqliteSetBusyHandler(con2, NULL)
    fresh <- try_begin()

    RSQLite::sqliteSetBusyHandler(con2, function(n) 1L)
    RSQLite::sqliteSetBusyHandler(con2, NULL)
    after_function <- try_begin()

    RSQLite::sqliteSetBusyHandler(con2, 10000L)
    RSQLite::sqliteSetBusyHandler(con2, NULL)
    after_timeout <- try_begin()

    list(fresh = fresh, after_function = after_function, after_timeout = after_timeout)
  })

  for (res in out) {
    expect_match(res$msg, "database is locked")
    expect_lt(res$time, 5)
  }
})

test_that("busy_handler replaces the previous one and survives dbDisconnect() (#968)", {
  skip_on_cran()

  # A regression aborts R, so the busy events run in a subprocess.
  # This test makes use of the installed package!
  out <- callr::r(function() {
    dbfile <- tempfile()
    con1 <- DBI::dbConnect(RSQLite::SQLite(), dbfile)
    on.exit(DBI::dbDisconnect(con1), add = TRUE)
    DBI::dbExecute(con1, "CREATE TABLE t (x)")
    con2 <- DBI::dbConnect(RSQLite::SQLite(), dbfile)

    calls <- c(old = 0L, new = 0L, after_timeout = 0L, at_disconnect = 0L)
    counter <- function(name) {
      force(name)
      function(n) {
        calls[[name]] <<- calls[[name]] + 1L
        if (n >= 2) 0L else 1L
      }
    }
    try_begin <- function() {
      tryCatch(
        DBI::dbExecute(con2, "BEGIN IMMEDIATE"),
        error = conditionMessage
      )
    }

    DBI::dbExecute(con1, "BEGIN IMMEDIATE")

    RSQLite::sqliteSetBusyHandler(con2, counter("old"))
    RSQLite::sqliteSetBusyHandler(con2, counter("new"))
    replaced <- try_begin()

    RSQLite::sqliteSetBusyHandler(con2, 10000L)
    RSQLite::sqliteSetBusyHandler(con2, counter("after_timeout"))
    after_timeout <- try_begin()

    DBI::dbExecute(con1, "COMMIT")

    # The handler is still set when the connection is closed
    # while a result keeps the SQLite handle alive.
    RSQLite::sqliteSetBusyHandler(con2, counter("at_disconnect"))
    res <- DBI::dbSendQuery(con2, "SELECT * FROM t WHERE x = ?")
    suppressWarnings(DBI::dbDisconnect(con2))
    gc()
    DBI::dbExecute(con1, "BEGIN EXCLUSIVE")
    DBI::dbExecute(con1, "INSERT INTO t VALUES (1)")
    try(DBI::dbBind(res, list(1)), silent = TRUE)
    DBI::dbClearResult(res)
    DBI::dbExecute(con1, "COMMIT")

    list(calls = calls, replaced = replaced, after_timeout = after_timeout)
  })

  expect_match(out$replaced, "database is locked")
  expect_match(out$after_timeout, "database is locked")
  expect_equal(
    out$calls,
    c(old = 0L, new = 3L, after_timeout = 3L, at_disconnect = 0L)
  )
})
