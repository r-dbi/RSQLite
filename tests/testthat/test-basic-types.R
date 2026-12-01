basicDf <- data.frame(
  name = c("Alice", "Bob", "Carl", "NA", NA),
  fldInt = as.integer(c(as.integer(1:4), NA)),
  fldDbl = as.double(c(1.1, 2.2, 3.3, 4.4, NA)),
  stringsAsFactors = FALSE
)

test_that("round-trip leaves data.frame unchanged", {
  db <- memory_db()
  on.exit(dbDisconnect(db), add = TRUE)

  dbWriteTable(db, "t1", basicDf, row.names = FALSE)

  expect_equal(dbGetQuery(db, "select * from t1"), basicDf)
  expect_equal(dbReadTable(db, "t1"), basicDf)
})

test_that("NAs work in first row", {
  db <- memory_db()
  on.exit(dbDisconnect(db), add = TRUE)

  na_first <- basicDf[c(5, 1:4), ]
  rownames(na_first) <- NULL
  dbWriteTable(db, "t1", na_first, row.names = FALSE)

  expect_equal(dbReadTable(db, "t1"), na_first)
})

test_that("row-by-row fetch is equivalent", {
  db <- memory_db()
  on.exit(dbDisconnect(db), add = TRUE)

  dbWriteTable(db, "t1", basicDf, row.names = FALSE)

  rs <- dbSendQuery(db, "SELECT * FROM t1")
  on.exit(
    {
      dbClearResult(rs)
      dbDisconnect(db)
    },
    add = FALSE
  )
  for (i in 1:5) {
    row <- dbFetch(rs, 1L)
    expect_equal(row, basicDf[i, ], ignore_attr = TRUE)
  }

  row <- dbFetch(rs, 1L)
  expect_equal(nrow(row), 0L)

  expect_true(dbHasCompleted(rs))
})

test_that("column types as expected in presence of NULLs", {
  db <- memory_db()
  on.exit(dbDisconnect(db), add = TRUE)

  dbWriteTable(db, "t1", datasets::USArrests)

  a1 <- dbGetQuery(db, "SELECT Murder/(Murder - 8.1) FROM t1 LIMIT 10")
  expect_type(a1[[1]], "double")

  # Type inference now works properly in presence of NULL values (#74)
  a2 <- dbGetQuery(db, "SELECT Murder/(Murder - 13.2) FROM t1 LIMIT 10")
  expect_type(a2[[1]], "double")
})

test_that("correct number of columns, even if 0 rows", {
  db <- memory_db()
  on.exit(dbDisconnect(db), add = TRUE)

  ans <- dbGetQuery(db, "select 1 as a, 2 as b where 1")
  expect_equal(dim(ans), c(1L, 2L))

  ans <- dbGetQuery(db, "select 1 as a, 2 as b where 0")
  expect_equal(dim(ans), c(0L, 2L))
})

test_that("BLOBs retrieve as blob objects", {
  con <- memory_db()
  on.exit(dbDisconnect(con), add = TRUE)

  local <- data.frame(
    a = 1:10,
    z = I(lapply(paste("hello", 1:10), charToRaw))
  )
  dbWriteTable(con, "t1", local)

  remote <- dbReadTable(con, "t1")
  expect_equal(remote$z, blob::as_blob(unclass(local$z)))
})

test_that("integers are upscaled to reals", {
  con <- memory_db()
  on.exit(dbDisconnect(con))

  expect_equal(
    dbGetQuery(con, "SELECT 1 AS a UNION SELECT 2.5 ORDER BY a")$a,
    c(1, 2.5)
  )
  expect_equal(
    dbGetQuery(con, "SELECT 3 AS a UNION SELECT 2.5 ORDER BY a")$a,
    c(2.5, 3)
  )
})

test_that("warnings on mixed data types (#161)", {
  con <- memory_db()
  on.exit(dbDisconnect(con))

  expect_warning(
    expect_equal(
      dbGetQuery(con, "SELECT 30000000000 AS a UNION SELECT 2.5 ORDER BY a")$a,
      c(2.5, 3e10)
    ),
    "Column `a`: mixed type, first seen values of type real, coercing other values of type integer64",
    fixed = TRUE
  )

  expect_warning(
    expect_equal(
      dbGetQuery(con, "SELECT 10000000000 AS a UNION SELECT 2.5e10 ORDER BY a")$a,
      bit64::as.integer64(c(1e10, 2.5e10))
    ),
    "Column `a`: mixed type, first seen values of type integer64, coercing other values of type real",
    fixed = TRUE
  )

  expect_warning(
    expect_equal(
      dbGetQuery(con, "SELECT 'a' AS a, 1 as id UNION SELECT 2, 2 UNION SELECT 2.5, 3 ORDER BY id")$a,
      c("a", "2", "2.5")
    ),
    "Column `a`: mixed type, first seen values of type string, coercing other values of type integer, real",
    fixed = TRUE
  )
})

test_that("a full integer column that meets a real or 64-bit value keeps all rows (#879)", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  # 100 integers fill the first storage exactly,
  # so the next value spills over twice.
  dbExecute(con, "CREATE TABLE t (x)")
  dbExecute(con, paste(
    "WITH RECURSIVE s(v) AS (SELECT 1 UNION ALL SELECT v + 1 FROM s WHERE v < 100)",
    "INSERT INTO t SELECT v FROM s"
  ))

  dbExecute(con, "INSERT INTO t VALUES (1.5)")
  out <- suppressWarnings(dbGetQuery(con, "SELECT x FROM t"))
  expect_identical(out$x, c(1:100, 1.5))

  dbExecute(con, "UPDATE t SET x = 5000000000 WHERE x = 1.5")
  out <- suppressWarnings(dbGetQuery(con, "SELECT x FROM t"))
  expect_identical(out$x, bit64::as.integer64(c(1:100, 5000000000)))
})

test_that("text beyond 32 bits in an integer column turns it into integer64 (#957)", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  # The first value makes `x` an integer column.
  # Text converts as with CAST(x AS INTEGER), saturating beyond 64 bits;
  # the smallest 64-bit integer is NA in integer64.
  sql <- paste(
    "WITH t(i, x) AS (VALUES (1, 1), (2, '5000000000'), (3, '-5000000000'),",
    "(4, '9223372036854775808'), (5, '-9223372036854775809'), (6, '12'))",
    "SELECT x FROM t ORDER BY i"
  )
  expected <- bit64::as.integer64(
    c("1", "5000000000", "-5000000000", "9223372036854775807", NA, "12")
  )

  expect_warning(
    out <- dbGetQuery(con, sql),
    "Column `x`: mixed type, first seen values of type integer64, coercing other values of type string",
    fixed = TRUE
  )
  expect_identical(out$x, expected)

  con_numeric <- dbConnect(SQLite(), ":memory:", bigint = "numeric")
  on.exit(dbDisconnect(con_numeric), add = TRUE)
  out <- suppressWarnings(dbGetQuery(con_numeric, sql))
  expect_identical(out$x, c(1, 5e9, -5e9, 2^63, NA, 12))

  # Text within 32 bits keeps the column integer
  expect_warning(
    out <- dbGetQuery(con, "SELECT 1 AS x UNION ALL SELECT '-12'"),
    "Column `x`: mixed type, first seen values of type integer, coercing other values of type string",
    fixed = TRUE
  )
  expect_identical(out$x, c(1L, -12L))
})

test_that("the smallest 32-bit integer is read as integer64, not as NA", {
  con <- dbConnect(SQLite(), ":memory:")
  on.exit(dbDisconnect(con), add = TRUE)

  # -2147483648 is NA_integer_ in R.
  out <- dbGetQuery(con, "SELECT -2147483648 AS x")
  expect_identical(out$x, bit64::as.integer64("-2147483648"))

  out <- dbGetQuery(con, "SELECT 1 AS x UNION ALL SELECT -2147483648")
  expect_identical(out$x, bit64::as.integer64(c("1", "-2147483648")))

  expect_warning(
    out <- dbGetQuery(con, "SELECT 1 AS x UNION ALL SELECT '-2147483648'"),
    "Column `x`: mixed type, first seen values of type integer64, coercing other values of type string",
    fixed = TRUE
  )
  expect_identical(out$x, bit64::as.integer64(c("1", "-2147483648")))

  out <- dbGetQuery(con, "SELECT -2147483647 AS x")
  expect_identical(out$x, -2147483647L)
})
