# Specific to RSQLite
test_that("fails with bad arguments", {
  dbfile <- tempfile()
  con <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con), add = TRUE)

  badnames <- list(
    "must be" = 1:5,
    "length" = character(0),
    "is[.]na" = as.character(NA)
  )
  for (i in seq_along(badnames)) {
    expect_error(sqliteCopyDatabase(con, badnames[[i]]), names(badnames)[[i]])
  }
})

# Specific to RSQLite
test_that("can backup memory db to connection", {
  con1 <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con1), add = TRUE)

  dbWriteTable(con1, "mtcars", mtcars)

  dbfile <- tempfile()
  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)
  sqliteCopyDatabase(con1, con2)

  con3 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con3), add = TRUE)

  expect_true(dbExistsTable(con3, "mtcars"))
})

# Specific to RSQLite
test_that("can backup memory db to file", {
  con1 <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con1), add = TRUE)

  dbWriteTable(con1, "mtcars", mtcars)

  dbfile <- tempfile()
  sqliteCopyDatabase(con1, dbfile)

  con2 <- dbConnect(SQLite(), dbfile)
  on.exit(dbDisconnect(con2), add = TRUE)

  expect_true(dbExistsTable(con2, "mtcars"))
})

# Specific to RSQLite
test_that("can backup to connection", {
  con1 <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con1), add = TRUE)

  dbWriteTable(con1, "mtcars", mtcars)

  con2 <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con2), add = TRUE)

  sqliteCopyDatabase(con1, con2)

  expect_true(dbExistsTable(con2, "mtcars"))
})

test_that("sqliteCopyDatabase() fails for a closed source connection", {
  skip_unless_callr_loads_tested_rsqlite()

  # It crashed R before
  out <- callr::r(function() {
    from <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    DBI::dbDisconnect(from)
    to <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    on.exit(DBI::dbDisconnect(to))
    tryCatch(RSQLite::sqliteCopyDatabase(from, to), error = conditionMessage)
  })

  expect_match(out, "Invalid or closed connection")
})

test_that("sqliteCopyDatabase() fails for a closed target connection", {
  from <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(from))
  to <- dbConnect(SQLite(), ":memory:")
  dbDisconnect(to)
  expect_error(sqliteCopyDatabase(from, to), "Invalid or closed connection")
})

test_that("sqliteCopyDatabase() fails for the same connection as source and destination", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con))
  dbWriteTable(con, "t", data.frame(a = 1:3))

  # It crashed R before
  cnd <- expect_error(
    sqliteCopyDatabase(con, con),
    "Could not start copy:\nsource and destination must be distinct",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(cnd$code, 1L)
  expect_identical(conditionCall(cnd), quote(sqliteCopyDatabase(con, con)))
  expect_identical(dbReadTable(con, "t"), data.frame(a = 1:3))
})

test_that("sqliteCopyDatabase() releases the destination after a failed copy", {
  path <- withr::local_tempfile(fileext = ".sqlite")
  to <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(to), add = TRUE)
  dbExecute(to, "PRAGMA page_size = 1024")
  dbGetQuery(to, "PRAGMA journal_mode = WAL")
  dbExecute(to, "CREATE TABLE x (a)")

  from <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(from), add = TRUE)
  dbExecute(from, "PRAGMA page_size = 8192")
  dbWriteTable(from, "t", data.frame(a = 1:3))

  # SQLite can't copy into a WAL database with a different page size,
  # and fails after locking the destination.
  expect_error(sqliteCopyDatabase(from, to), "Failed to copy all data:", fixed = TRUE)

  other <- dbConnect(SQLite(), path)
  on.exit(dbDisconnect(other), add = TRUE)
  dbExecute(other, "PRAGMA busy_timeout = 0")
  expect_identical(dbExecute(other, "INSERT INTO x VALUES (1)"), 1L)
  expect_identical(dbExecute(to, "INSERT INTO x VALUES (2)"), 1L)
  expect_identical(dbGetQuery(other, "SELECT a FROM x ORDER BY a")$a, 1:2)
  dbWriteTable(from, "u", data.frame(b = 1))
  expect_identical(dbListTables(from), c("t", "u"))
})
