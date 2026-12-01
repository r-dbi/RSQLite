test_that("dbBind() refuses text over the length limit", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_error(
    dbBind(res, list(strrep("a", 31))),
    "Can't bind parameter 1 in row 1: string or blob too big",
    fixed = TRUE
  )

  dbBind(res, list(strrep("a", 30)))
  expect_identical(dbFetch(res)$x, strrep("a", 30))
})

test_that("dbBind() refuses a blob over the length limit", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  expect_error(
    dbBind(res, list(list(as.raw(seq_len(31))))),
    "Can't bind parameter 1 in row 1: string or blob too big",
    fixed = TRUE
  )

  dbBind(res, list(list(as.raw(seq_len(30)))))
  expect_identical(dbFetch(res)$x[[1]], as.raw(seq_len(30)))
})

test_that("dbBind() names the parameter and the row it can't bind", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT :y AS y, :x AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(x = c("a", strrep("a", 31)), y = 1:2))
  expect_error(
    dbFetch(res),
    "Can't bind parameter 2 (:x) in row 2: string or blob too big",
    fixed = TRUE
  )
  expect_true(dbHasCompleted(res))
  expect_equal(nrow(dbFetch(res)), 0L)

  dbBind(res, list(x = "b", y = 3L))
  expect_identical(dbFetch(res), data.frame(y = 3L, x = "b"))
})

test_that("a failed dbBind() leaves a result that can be cleared", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  expect_error(dbBind(res, list(strrep("a", 31))), "too big")
  expect_silent(dbClearResult(res))
  expect_false(dbIsValid(res))
})

test_that("dbExecute() refuses a value over the length limit", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x TEXT)")
  connection_limit_length(con@ptr, 30L)

  expect_error(
    dbExecute(con, "INSERT INTO t VALUES (?)", params = list(strrep("a", 31))),
    "string or blob too big",
    fixed = TRUE
  )
  expect_identical(dbGetQuery(con, "SELECT COUNT(*) AS n FROM t")$n, 0L)
})

test_that("a failed dbBind() leaves a fetched result unbound", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list("ok"))
  expect_identical(dbFetch(res)$x, "ok")
  expect_equal(dbGetRowCount(res), 1L)

  expect_error(dbBind(res, list(strrep("a", 31))), "too big")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0L)
  expect_error(dbFetch(res), "needs to be bound")
  expect_equal(dbGetRowCount(res), 0L)

  dbBind(res, list("again"))
  expect_identical(dbFetch(res)$x, "again")
})

test_that("a failed dbBind() leaves a statement unbound", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x TEXT)")
  connection_limit_length(con@ptr, 30L)

  res <- dbSendStatement(con, "INSERT INTO t VALUES (?)")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(c("a", "b")))
  expect_equal(dbGetRowsAffected(res), 2L)

  expect_error(dbBind(res, list(strrep("a", 31))), "too big")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0L)

  dbBind(res, list("c"))
  expect_equal(dbGetRowsAffected(res), 1L)
})

test_that("an unsupported parameter type leaves an unbound result", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(c("a", "b")))
  expect_identical(dbFetch(res, 1)$x, "a")
  expect_false(dbHasCompleted(res))

  expect_error(dbBind(res, list(list(1))), "raw vectors")
  expect_false(dbHasCompleted(res))
  expect_error(dbFetch(res), "needs to be bound")

  dbBind(res, list("c"))
  expect_identical(dbFetch(res)$x, "c")
})

test_that("a failed dbBind() leaves the result unbound whichever row fails", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE u (x INTEGER UNIQUE)")

  res <- dbSendStatement(con, "INSERT INTO u VALUES (?)")

  # The third row fails in the statement, after the first two were written
  expect_error(dbBind(res, list(c(1L, 2L, 1L, 3L))), "UNIQUE")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 2L)
  expect_error(dbFetch(res), "needs to be bound")

  # The first row fails to bind
  expect_error(dbBind(res, list(list(1))), "raw vectors")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0L)
  expect_error(dbFetch(res), "needs to be bound")
  expect_equal(dbGetRowCount(res), 0L)

  # A new bind counts its own changes
  dbBind(res, list(3:4))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 2L)
  dbClearResult(res)

  expect_equal(dbGetQuery(con, "SELECT x FROM u ORDER BY x")$x, 1:4)
})

test_that("a query whose first row fails in dbBind() asks for a new bind", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT json(?) AS j")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # The first row fails in the statement
  expect_error(dbBind(res, list(c("oops", "[2]"))), "malformed JSON")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0L)
  expect_error(dbFetch(res), "needs to be bound")
  expect_equal(dbGetRowCount(res), 0L)

  dbBind(res, list(c("[1]", "[2]")))
  expect_equal(dbFetch(res)$j, c("[1]", "[2]"))
  expect_true(dbHasCompleted(res))
})

test_that("dbColumnInfo() after a failed dbBind() is the same as before binding", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT json(?) AS j, 1 AS one")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  info <- dbColumnInfo(res)
  expect_error(dbBind(res, list("oops")), "malformed JSON")
  expect_identical(dbColumnInfo(res), info)
})

test_that("dbBind() with input refused before binding keeps the previous binding", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(1:3))
  dbFetch(res, n = 1)
  # Wrong number of parameters
  expect_error(dbBind(res, list(1, 2)))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1)
  expect_equal(dbFetch(res)$x, 2:3)
})

test_that("dbBind() binds a list whose names are all empty by position", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS a, ? AS b")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, setNames(list(1L, 2L), c("", "")))
  expect_identical(dbFetch(res), data.frame(a = 1L, b = 2L))
})

test_that("dbBind() binds a list whose names are all empty to numbered placeholders", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ?2 AS a, ?1 AS b")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, setNames(list(1L, 2L), c("", "")))
  expect_identical(dbFetch(res), data.frame(a = 2L, b = 1L))
})

test_that("dbBind() refuses names for anonymous placeholders if any is set", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS a, ? AS b")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  msg <- "Cannot use named parameters for anonymous/numbered placeholders"
  expect_error(dbBind(res, list(x = 1L, y = 2L)), msg, fixed = TRUE)
  expect_error(dbBind(res, setNames(list(1L, 2L), c("x", ""))), msg, fixed = TRUE)
  expect_error(dbBind(res, setNames(list(1L, 2L), c(NA, ""))), msg, fixed = TRUE)
})
