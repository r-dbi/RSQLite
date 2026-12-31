# A list of parameters binds one parameter set per element of its vectors,
# and the statement runs once for each set.

test_that("parameters that don't match the placeholders give errors", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  bind_error <- function(sql, params) {
    tryCatch(dbGetQuery(con, sql, params = params), error = conditionMessage)
  }

  # Named placeholders take the parameters by name
  expect_identical(
    bind_error("SELECT :a, :b", list(b = 1)),
    "No value given for placeholder a"
  )
  expect_identical(
    bind_error("SELECT :a, :b", list(1, 2)),
    "No value given for placeholder a, b"
  )
  expect_identical(
    bind_error("SELECT :a", list(a = 1, b = 2, c = 3)),
    "Named parameters not used in query: b, c"
  )

  # Anonymous and numbered placeholders take them by position
  expect_identical(
    bind_error("SELECT ?", list(a = 1)),
    "Cannot use named parameters for anonymous/numbered placeholders"
  )
  expect_identical(
    bind_error("SELECT ?1", list(a = 1)),
    "Cannot use named parameters for anonymous/numbered placeholders"
  )
  expect_identical(
    bind_error("SELECT ?", list(1, 2)),
    "Query requires 1 params; 2 supplied."
  )
  expect_identical(
    bind_error("SELECT ?, :a", list(1, 2)),
    "Cannot mix anonymous and named/numbered placeholders in query"
  )
  expect_identical(
    bind_error("SELECT ?1, :a", list(1, 2)),
    "Cannot mix numbered and named placeholders in query"
  )

  # A query without placeholders takes no parameters,
  # and those of an unnamed list count as named parameters it doesn't use
  expect_identical(
    bind_error("SELECT 1", list()),
    "Query does not require parameters."
  )
  expect_identical(
    bind_error("SELECT 1", list(a = 1)),
    "Named parameters not used in query: a"
  )
  expect_identical(
    bind_error("SELECT 1", list(1, 2)),
    "Named parameters not used in query: "
  )
})

test_that("named parameters bind to their placeholders in any order", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  out <- dbGetQuery(
    con,
    "SELECT :a AS a, $b AS b, @c AS c",
    params = list(c = 3, a = 1, b = 2)
  )
  expect_equal(out, data.frame(a = 1, b = 2, c = 3))

  # Named parameters that the query doesn't use only warn,
  # as for `dbGetPreparedQuery()`
  res <- dbSendQuery(con, "SELECT :a AS a")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  expect_warning(
    db_bind(res, list(b = 2, a = 1), allow_named_superset = TRUE),
    "^Named parameters not used in query: b$"
  )
  expect_equal(dbFetch(res)$a, 1)
})

test_that("a vector of a type that can't be bound gives an error", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  cnd <- expect_error(
    dbBind(res, list(1i)),
    "Don't know how to handle parameter of type complex.",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(cnd$code, 1L)
  expect_error(dbFetch(res), "needs to be bound")

  dbBind(res, list(1L))
  expect_equal(dbFetch(res)$x, 1L)
})

test_that("each parameter set runs the statement once", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE t (x INTEGER)")
  expect_equal(
    dbExecute(con, "INSERT INTO t VALUES (?)", params = list(1:3)),
    3L
  )

  # A set returns any number of rows
  out <- dbGetQuery(
    con,
    "SELECT x FROM t WHERE x >= ? ORDER BY x",
    params = list(c(3L, 4L, 2L))
  )
  expect_equal(out$x, c(3L, 2L, 3L))

  # Fetches go on across the sets
  res <- dbSendQuery(con, "SELECT x FROM t WHERE x <= ? ORDER BY x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, list(c(2L, 0L, 3L)))
  expect_equal(dbFetch(res, n = 3)$x, c(1L, 2L, 1L))
  expect_false(dbHasCompleted(res))
  expect_equal(dbFetch(res, n = 3)$x, 2:3)
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 5L)
})

test_that("each type of vector binds its values and missing values", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  out <- dbGetQuery(
    con,
    "SELECT ? AS l, ? AS i, ? AS d, ? AS s, ? AS b, ? AS i64",
    params = list(
      c(TRUE, NA, FALSE),
      c(1L, NA, 3L),
      c(1.5, NA, 3.5),
      c("a", NA, "c"),
      blob::blob(as.raw(1), NULL, as.raw(3)),
      bit64::as.integer64(c(2^40, NA, 3))
    )
  )
  expect_equal(out$l, c(1L, NA, 0L))
  expect_equal(out$i, c(1L, NA, 3L))
  expect_equal(out$d, c(1.5, NA, 3.5))
  expect_equal(out$s, c("a", NA, "c"))
  expect_equal(out$b, blob::blob(as.raw(1), NULL, as.raw(3)))
  expect_equal(out$i64, bit64::as.integer64(c(2^40, NA, 3)))
})

test_that("parameters of length zero don't run the statement", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE t (x)")
  expect_equal(
    dbExecute(con, "INSERT INTO t VALUES (?)", params = list(integer())),
    0L
  )
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, list(character()))
  expect_true(dbHasCompleted(res))
  out <- dbFetch(res)
  expect_equal(nrow(out), 0L)
  expect_named(out, "x")
  expect_equal(dbGetRowCount(res), 0L)
  expect_equal(dbGetRowsAffected(res), 0L)

  dbBind(res, list("a"))
  expect_false(dbHasCompleted(res))
  expect_equal(dbFetch(res)$x, "a")
})

test_that("a later parameter set that fails to bind in dbBind() keeps the changes before it", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  dbExecute(con, "CREATE TABLE t (x BLOB)")
  res <- dbSendStatement(con, "INSERT INTO t VALUES (?)")
  connection_limit_length(con@ptr, 30L)

  cnd <- expect_error(
    dbBind(res, list(list(as.raw(1), as.raw(2), as.raw(seq_len(31)), as.raw(4)))),
    "Can't bind parameter 1 in row 3: string or blob too big.",
    fixed = TRUE,
    class = "RSQLite_error_toobig"
  )
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 2L)
  expect_error(dbFetch(res), "needs to be bound")
  dbClearResult(res)

  expect_equal(
    dbGetQuery(con, "SELECT x FROM t")$x,
    blob::blob(as.raw(1), as.raw(2))
  )
})

test_that("a later parameter set that SQLite refuses in dbBind() leaves the result unbound", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT :x AS x WHERE :x <> 'skip'")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # The first set returns no row, so dbBind() goes on to the second one
  cnd <- expect_error(
    dbBind(res, list(x = c("skip", strrep("a", 31)))),
    "Can't bind parameter 1 (:x) in row 2: string or blob too big.",
    fixed = TRUE,
    class = "RSQLite_error_toobig"
  )
  expect_identical(cnd$code, 18L)
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
  expect_false(dbHasCompleted(res))
  expect_error(dbFetch(res), "needs to be bound")
  expect_equal(dbGetRowCount(res), 0L)

  dbBind(res, list(x = c("skip", "b")))
  expect_identical(dbFetch(res)$x, "b")
})

test_that("a later parameter set that SQLite refuses in a fetch gives the rows before it", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  connection_limit_length(con@ptr, 30L)

  res <- dbSendQuery(con, "SELECT :x AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(x = c("a", "b", strrep("a", 31), "d")))
  cnd <- expect_error(
    dbFetch(res),
    "Can't bind parameter 1 (:x) in row 3: string or blob too big.",
    fixed = TRUE,
    class = "RSQLite_error_toobig"
  )
  expect_identical(cnd$extended_code, 18L)
  expect_identical(cnd$rows, data.frame(x = c("a", "b")))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
  expect_equal(nrow(dbFetch(res)), 0L)

  # A new bind starts afresh
  dbBind(res, list(x = "e"))
  expect_identical(dbFetch(res)$x, "e")
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("a new bind replaces the parameter sets left", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(1:3))
  expect_equal(dbFetch(res, n = 1)$x, 1L)

  dbBind(res, list(5:6))
  expect_equal(dbGetRowCount(res), 0L)
  expect_equal(dbFetch(res)$x, 5:6)
  expect_true(dbHasCompleted(res))

  dbBind(res, list(7L))
  expect_false(dbHasCompleted(res))
  expect_equal(dbFetch(res)$x, 7L)
  expect_equal(dbGetRowCount(res), 1L)
})

test_that("bound parameters stay valid across fetches", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS s, ? AS d")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  # Only the result refers to the vectors made here
  dbBind(res, list(as.character(1:1000), as.numeric(1:1000) / 2))

  out <- NULL
  while (!dbHasCompleted(res)) {
    gc()
    out <- rbind(out, dbFetch(res, n = 100))
  }
  expect_equal(out$s, as.character(1:1000))
  expect_equal(out$d, (1:1000) / 2)
})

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

test_that("an unsupported parameter type keeps the previous binding", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  res <- dbSendQuery(con, "SELECT ? AS x")
  on.exit(dbClearResult(res), add = TRUE, after = FALSE)

  dbBind(res, list(c("a", "b")))
  expect_identical(dbFetch(res, 1)$x, "a")
  expect_false(dbHasCompleted(res))

  expect_error(dbBind(res, list(list(1))), "raw vectors")
  expect_false(dbHasCompleted(res))
  expect_identical(dbFetch(res)$x, "b")

  dbBind(res, list("c"))
  expect_identical(dbFetch(res)$x, "c")
})

test_that("a failed dbBind() leaves the result unbound whichever row fails", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE u (x INTEGER UNIQUE)")

  res <- dbSendStatement(con, "INSERT INTO u VALUES (?)")
  connection_limit_length(con@ptr, 30L)

  # The third row fails in the statement, after the first two were written
  expect_error(dbBind(res, list(c(1L, 2L, 1L, 3L))), "UNIQUE")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 2L)
  expect_error(dbFetch(res), "needs to be bound")

  # The first row fails to bind
  expect_error(dbBind(res, list(strrep("a", 31))), "too big")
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
  # A vector of a type that can't be bound, also of length zero
  expect_error(dbBind(res, list(1i)), "type complex", class = "RSQLite_error_error")
  expect_error(dbBind(res, list(complex(0))), "type complex", class = "RSQLite_error_error")
  expect_error(dbBind(res, list(raw(0))), "type raw", class = "RSQLite_error_error")
  # A list with an element that can't be bound, after one that can
  expect_error(
    dbBind(res, list(list(as.raw(1), 1))),
    "Can only bind lists of raw vectors (or NULL)",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1)
  expect_equal(dbFetch(res)$x, 2:3)
})

test_that("dbBind() runs no parameter set of a vector of a type it can't bind", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x, y)")

  res <- dbSendStatement(con, "INSERT INTO t VALUES (?, ?)")
  on.exit(if (dbIsValid(res)) dbClearResult(res), add = TRUE, after = FALSE)
  dbBind(res, list(1:2, 3:4))

  bad <- list(
    list(3:5, list(as.raw(1), NULL, "c")),
    list(3:4, c(1i, 2i)),
    list(integer(0), complex(0)),
    list(integer(0), raw(0))
  )
  for (params in bad) {
    expect_error(dbBind(res, params), class = "RSQLite_error_error")
    expect_true(dbHasCompleted(res))
    expect_equal(dbGetRowsAffected(res), 2L)
  }
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT x FROM t")$x, 1:2)
})

test_that("dbGetQuery() refuses a list element it can't bind in dbBind(), before any row runs", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)
  dbExecute(con, "CREATE TABLE t (x)")

  cnd <- expect_error(
    dbGetQuery(
      con,
      "INSERT INTO t VALUES (?) RETURNING x",
      params = list(list(as.raw(1), as.raw(2), 1))
    ),
    "Can only bind lists of raw vectors (or NULL)",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(conditionCall(cnd)[[1]], quote(dbBind))
  expect_null(cnd$rows)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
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
