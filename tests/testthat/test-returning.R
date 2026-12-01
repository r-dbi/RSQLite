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
  expect_identical(dbFetch(res), data.frame(x = integer()))
  expect_identical(dbGetRowCount(res), 0L)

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
