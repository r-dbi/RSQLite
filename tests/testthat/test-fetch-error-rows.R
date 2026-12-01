# The condition of an SQLite error in a fetch carries the rows
# that the fetch read before the error, see ?"RSQLite-conditions".

test_that("the error of a fetch carries the rows it read before the error", {
  con <- local_json_error_at_5()
  sql <- "SELECT id, id * 1.5 AS x, CAST(id AS BLOB) AS b, json(v) AS j FROM t1"
  ref <- dbGetQuery(con, paste(sql, "WHERE id BETWEEN 2 AND 4"))

  res <- dbSendQuery(con, sql)
  withr::defer(dbClearResult(res))
  expect_equal(dbFetch(res, n = 1)$id, 1L)

  err <- expect_error(dbFetch(res, n = 10), class = "RSQLite_error_error")
  expect_equal(conditionMessage(err), "malformed JSON")
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)

  # The rows are typed as the fetch would have returned them
  expect_identical(err$rows, ref)
})

test_that("the error of dbGetQuery() carries the rows it read before the error", {
  con <- local_json_error_at_5()

  err <- expect_error(
    dbGetQuery(con, "SELECT id, json(v) AS j FROM t1"),
    class = "RSQLite_error"
  )
  ref <- dbGetQuery(con, "SELECT id, json(v) AS j FROM t1 WHERE id < 5")
  expect_identical(err$rows, ref)

  # With parameters
  err <- expect_error(
    dbGetQuery(con, "SELECT id, json(v) AS j FROM t1 WHERE id >= ?", params = list(2L)),
    class = "RSQLite_error"
  )
  expect_identical(err$rows$id, 2:4)
})

test_that("the rows of an error get the row names that the fetch would set", {
  con <- local_json_error_at_5()
  sql <- "SELECT 'r' || id AS row_names, json(v) AS j FROM t1"

  err <- expect_error(dbGetQuery(con, sql, row.names = TRUE), class = "RSQLite_error")
  ref <- dbGetQuery(con, paste(sql, "WHERE id < 5"), row.names = TRUE)
  expect_identical(err$rows, ref)
  expect_equal(rownames(err$rows), paste0("r", 1:4))

  # Row names that can't be set leave the rows as they were read,
  # with the SQLite error
  err <- expect_error(dbGetQuery(con, sql, row.names = "nope"), class = "RSQLite_error")
  expect_equal(err$rows$row_names, paste0("r", 1:4))
})

test_that("the rows of an error are converted as `bigint` asks", {
  for (bigint in c("integer64", "integer", "numeric", "character")) {
    local({
      con <- local_json_error_at_5(bigint = bigint)
      sql <- "SELECT CAST(id AS INTEGER) * 4294967296 AS n, json(v) AS j FROM t1"

      err <- expect_error(dbGetQuery(con, sql), class = "RSQLite_error")
      ref <- suppressWarnings(dbGetQuery(con, paste(sql, "WHERE id < 5")))
      expect_identical(err$rows, ref, info = bigint)
    })
  }
})

test_that("the error kept past the rows of a fetch carries zero rows", {
  con <- local_json_error_at_5()
  res <- dbSendQuery(con, "SELECT id, json(v) AS j FROM t1")
  withr::defer(dbClearResult(res))

  # The step past row 4 fails, and the next fetch raises its error
  expect_equal(dbFetch(res, n = 4)$id, 1:4)
  err <- expect_error(dbFetch(res, n = 4), class = "RSQLite_error")
  expect_equal(nrow(err$rows), 0L)
  expect_identical(lapply(err$rows, class), list(id = "integer", j = "character"))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("the error of a later parameter set carries the rows before it", {
  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con))
  dbExecute(con, "CREATE TABLE k (x INTEGER UNIQUE)")

  err <- expect_error(
    dbGetQuery(
      con,
      "INSERT INTO k VALUES (?) RETURNING x",
      params = list(c(1L, 2L, 1L, 3L))
    ),
    class = "RSQLite_error_constraint"
  )
  expect_equal(err$extended_code_name, "SQLITE_CONSTRAINT_UNIQUE")
  expect_identical(err$rows, data.frame(x = 1:2))
})

test_that("other errors of a fetch carry no rows", {
  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con))
  dbExecute(con, "CREATE TABLE m (x)")
  dbExecute(con, "INSERT INTO m VALUES (1), (2), ('a'), (4)")

  # A warning of the conversion, made an error
  res <- dbSendQuery(con, "SELECT x FROM m")
  withr::defer(dbClearResult(res))
  err <- withr::with_options(
    list(warn = 2),
    expect_error(dbFetch(res), "mixed type")
  )
  expect_false(inherits(err, "RSQLite_error"))
  expect_null(err$rows)
  expect_equal(dbGetRowCount(res), 0L)
})

test_that("SQLite errors outside of a fetch have no rows field", {
  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con))
  dbExecute(con, "CREATE TABLE k (x INTEGER UNIQUE)")
  dbExecute(con, "INSERT INTO k VALUES (1)")

  # The first step runs in dbSendQuery() or dbBind()
  err <- expect_error(dbExecute(con, "INSERT INTO k VALUES (1)"), class = "RSQLite_error")
  expect_false("rows" %in% names(err))
  err <- expect_error(
    dbExecute(con, "INSERT INTO k VALUES (?)", params = list(1L)),
    class = "RSQLite_error"
  )
  expect_false("rows" %in% names(err))
  err <- expect_error(dbGetQuery(con, "SELECT nope"), class = "RSQLite_error")
  expect_false("rows" %in% names(err))
})
