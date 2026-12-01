test_that("a constraint error is classed and carries the result codes", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (a INTEGER UNIQUE)")
  dbExecute(con, "INSERT INTO t VALUES (1)")

  cnd <- expect_error(
    dbExecute(con, "INSERT INTO t VALUES (1)"),
    "UNIQUE constraint failed: t.a",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_identical(
    class(cnd),
    c(
      "RSQLite_error_constraint",
      "RSQLite_error",
      "rlang_error",
      "error",
      "condition"
    )
  )
  expect_identical(cnd$code, 19L)
  # SQLITE_CONSTRAINT_UNIQUE
  expect_identical(cnd$extended_code, 2067L)
  expect_identical(cnd$code_name, "SQLITE_CONSTRAINT")
  expect_identical(conditionMessage(cnd), "UNIQUE constraint failed: t.a")
  # dbExecute() sends the statement with dbSendQuery()
  expect_identical(conditionCall(cnd)[[1]], quote(dbSendQuery))
})

test_that("a syntax error is raised when the statement is prepared", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  cnd <- expect_error(
    dbSendQuery(con, "SELEC 1"),
    "near \"SELEC\": syntax error",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(cnd$code, 1L)
  expect_identical(cnd$extended_code, 1L)
  expect_identical(cnd$code_name, "SQLITE_ERROR")
  expect_identical(conditionCall(cnd)[[1]], quote(dbSendQuery))
})

test_that("a busy database raises an error with SQLITE_BUSY", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con), add = TRUE)
  dbWriteTable(con, "t", data.frame(a = 1:3))

  con2 <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteSetBusyHandler(con2, 0L)
  # Reads the schema, so that the error comes from the step
  expect_equal(dbGetQuery(con2, "SELECT a FROM t")$a, 1:3)

  dbExecute(con, "BEGIN EXCLUSIVE")
  on.exit(dbExecute(con, "ROLLBACK"), add = TRUE, after = FALSE)

  # The first step runs in dbSendQuery()
  cnd <- expect_error(
    dbGetQuery(con2, "SELECT a FROM t"),
    "database is locked",
    fixed = TRUE,
    class = "RSQLite_error_busy"
  )
  expect_identical(cnd$code, 5L)
  expect_identical(bitwAnd(cnd$extended_code, 255L), 5L)
  expect_identical(cnd$code_name, "SQLITE_BUSY")
  expect_identical(conditionCall(cnd)[[1]], quote(dbSendQuery))
})

test_that("a value that fails to bind raises an error with SQLite's code", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  cnd <- expect_error(
    dbBind(res, list(strrep("a", 31))),
    "Can't bind parameter 1 in row 1: string or blob too big",
    fixed = TRUE,
    class = "RSQLite_error_toobig"
  )
  expect_identical(cnd$code, 18L)
  expect_identical(cnd$extended_code, 18L)
  expect_identical(cnd$code_name, "SQLITE_TOOBIG")
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
})

test_that("a parameter of a type that can't be bound raises SQLITE_ERROR", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  cnd <- expect_error(
    dbGetQuery(con, "SELECT ? AS x", params = list(list(1))),
    "Can only bind lists of raw vectors (or NULL)",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(cnd$code, 1L)
  # dbGetQuery() binds the parameters with dbBind()
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
})

test_that("an error kept from reading ahead is classed when the next fetch raises it", {
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  withr::defer(dbClearResult(res))

  expect_equal(dbFetch(res, n = 4)$id, 1:4)
  cnd <- expect_error(
    dbFetch(res, n = 4),
    "malformed JSON",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(cnd$code, 1L)
  expect_identical(cnd$code_name, "SQLITE_ERROR")
  expect_identical(conditionCall(cnd), quote(dbFetch(res, n = 4)))
})

test_that("tryCatch() can handle SQLite errors by class", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (a INTEGER NOT NULL)")

  out <- tryCatch(
    dbExecute(con, "INSERT INTO t VALUES (NULL)"),
    RSQLite_error_constraint = function(e) e$extended_code
  )
  # SQLITE_CONSTRAINT_NOTNULL
  expect_identical(out, 1299L)

  out <- tryCatch(
    dbGetQuery(con, "SELECT * FROM nope"),
    RSQLite_error = function(e) e$code_name
  )
  expect_identical(out, "SQLITE_ERROR")
})

test_that("errors from RSQLite's own checks are not RSQLite_error", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  cnd <- expect_error(
    dbGetQuery(con, "SELECT ? AS x, ? AS y", params = list(1, 1:2)),
    "Parameter 2 does not have length 1"
  )
  expect_false(inherits(cnd, "RSQLite_error"))
})
