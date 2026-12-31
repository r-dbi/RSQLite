# The Arrow types of the columns of a result, see src/SqliteArrowColumn.h.
# Where they agree, chunks are compared with dbFetch() on a separate result.

test_that("integer, real and NULL columns become int64, double and null", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, i, r, n)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1, 1.5, NULL), (2, -2, -0.25, NULL)")

  chunks <- expect_same_chunks(con, "SELECT i, r, n FROM t ORDER BY id", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(i = "l", r = "g", n = "n"))
  expect_equal(
    arrow_values(chunks[[1]]),
    data.frame(i = c(1, -2), r = c(1.5, -0.25), n = NA)
  )
})

test_that("the first value that is not NULL decides the type", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, a, b, c REAL)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES",
    "(1, NULL, NULL, 1), (2, 2, 2.5, 2), (3, NULL, 3, NULL)"
  ))

  # A REAL column stores its integers as reals
  chunks <- expect_same_chunks(con, "SELECT a, b, c FROM t ORDER BY id", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(a = "l", b = "g", c = "g"))
  expect_identical(arrow_values(chunks[[1]])$b, c(NA, 2.5, 3))
})

test_that("integers widen to double when a real comes later in the chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, NULL), (3, 3), (4, 2.5)")

  chunks <- expect_same_chunks(con, "SELECT x FROM t ORDER BY id", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(x = "g"))
  expect_identical(arrow_values(chunks[[1]])$x, c(1, NA, 3, 2.5))
})

test_that("integers beyond 2^53 widen to the nearest double", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, -9223372036854775808), (2, 9007199254740991),",
    "(3, 9007199254740993), (4, 9223372036854775807), (5, 0.5)"
  ))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  # dbFetch() keeps integer64 there, and truncates the real with a warning;
  # -2^63 and 2^53 - 1 are exact as doubles
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `x`: 2 values of type integer rounded to the nearest double"
  )
  expect_equal(arrow_formats(chunk), c(x = "g"))
  expect_identical(arrow_values(chunk)$x, c(-2^63, 2^53 - 1, 2^53, 2^63, 0.5))
})

test_that("the first chunk fixes the types for the later chunks", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x, y, z INTEGER, w)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 1, NULL, NULL, 0.5),",
    "(2, 2.75, 2, 2, 9007199254740993),",
    "(3, -2.75, 3.5, NULL, -9223372036854775808),",
    "(4, 1e300, NULL, 4.5, 9223372036854775807),",
    "(5, -9e999, NULL, NULL, 9007199254740991)"
  ))
  res <- local_arrow_result(con, "SELECT x, y, z, w FROM t ORDER BY id")

  first <- fetch_arrow_chunk(res, 1)
  formats <- c(x = "l", y = "n", z = "l", w = "g")
  expect_equal(arrow_formats(first), formats)

  # A real in an int64 column is truncated toward zero,
  # and NULL beyond the range of int64;
  # an integer in a double column becomes the nearest double;
  # an integer or real value in a column of the null type is NULL;
  # one warning for each column and kind
  rest <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `x`: 2 values of type real truncated to int64",
    "Column `x`: 2 values of type real out of the range of int64, NULL is returned",
    "Column `y`: 2 values of type integer or real in a column of the null type, NULL is returned",
    "Column `z`: 1 value of type real truncated to int64",
    "Column `w`: 2 values of type integer rounded to the nearest double"
  ))
  expect_equal(arrow_formats(rest), formats)
  values <- arrow_values(rest, bit64::integer64())
  expect_equal(as.character(values$x), c("2", "-2", NA, NA))
  expect_equal(values$y, rep(NA, 4))
  expect_equal(as.character(values$z), c("2", NA, "4", NA))
  expect_identical(values$w, c(2^53, -2^63, 2^63, 2^53 - 1))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 5L)

  # Also in a chunk of no rows
  expect_equal(arrow_formats(fetch_arrow_chunk(res)), formats)
})

test_that("reals in an int64 column truncate toward zero, or become NULL", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 1), (2, 9.223372036854775807e18),",
    "(3, 1e999), (4, -1e999), (5, -0.0), (6, 4.9e-324), (7, -2.5),",
    "(8, -9.223372036854775808e18), (9, 9.223372036854774784e18)"
  ))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")

  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(x = "l"))
  # -0.0 and the integral reals keep their value
  rest <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `x`: 2 values of type real truncated to int64",
    "Column `x`: 3 values of type real out of the range of int64, NULL is returned"
  ))
  expect_equal(arrow_formats(rest), c(x = "l"))

  # 9.223372036854775807e18 is 2^63 as a double, beyond the range of int64;
  # -2^63 and the largest double below 2^63 are within it
  values <- arrow_values(rest, bit64::integer64())
  expect_equal(
    as.character(values$x),
    c(NA, NA, NA, "0", "0", "-2", NA, "9223372036854774784")
  )
  # bit64 reads -2^63 as NA, but only the first three values are NULL
  expect_equal(rest$children$x$null_count, 3)
})

test_that("values that a type fixed by the first chunk changes are reported", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, c FLOATING POINT)")
  dbExecute(con, "INSERT INTO t VALUES (1, NULL), (2, 3.9)")

  # FLOATING POINT has INTEGER affinity, and keeps 3.9 as a real
  res <- local_arrow_result(con, "SELECT c FROM t ORDER BY id")
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(c = "l"))
  rest <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `c`: 1 value of type real truncated to int64"
  )
  expect_equal(arrow_formats(rest), c(c = "l"))
  expect_equal(as.character(arrow_values(rest, bit64::integer64())$c), "3")
  dbClearResult(res)

  # An expression has no declared type
  res <- local_arrow_result(
    con,
    "SELECT CASE WHEN id > 1 THEN 2.5 END AS e FROM t ORDER BY id"
  )
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(e = "n"))
  rest <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `e`: 1 value of type real in a column of the null type, NULL is returned"
  )
  expect_equal(arrow_formats(rest), c(e = "n"))
  expect_identical(arrow_values(rest)$e, NA)
})

test_that("text and blobs in a column of the null type are NULL", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER)")
  dbExecute(con, "INSERT INTO t VALUES (1), (2), (3)")
  res <- local_arrow_result(
    con,
    "SELECT CASE WHEN id = 2 THEN 'a' WHEN id = 3 THEN x'00' END AS e FROM t ORDER BY id"
  )

  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(e = "n"))
  rest <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `e`: 2 values of type text or blob in a column of the null type, NULL is returned"
  )
  expect_valid_chunk(rest)
  expect_equal(arrow_formats(rest), c(e = "n"))
  expect_identical(arrow_values(rest)$e, c(NA, NA))
  expect_true(dbHasCompleted(res))
})

test_that("declared types take their affinity by SQLite's rules", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, paste(
    "CREATE TABLE t (a FLOATING POINT, b CHARINT, c STRING,",
    "d DOUBLE PRECISION, e NUMERIC(10,2), v VARCHAR, w CLOB, x BLOB)"
  ))
  dbExecute(con, paste(
    "INSERT INTO t VALUES",
    "(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)"
  ))

  # As dbFetch() types these columns;
  # VARCHAR and CLOB have TEXT affinity
  sql <- "SELECT * FROM t"
  expect_equal(
    vapply(dbGetQuery(con, sql), function(x) class(x)[[1]], ""),
    c(
      a = "integer", b = "integer", c = "numeric", d = "numeric",
      e = "numeric", v = "character", w = "character", x = "blob"
    )
  )
  chunks <- expect_same_chunks(con, sql, -1)
  expect_equal(
    arrow_formats(chunks[[1]]),
    c(a = "l", b = "l", c = "g", d = "g", e = "g", v = "u", w = "u", x = "z")
  )
})

test_that("integers in a double column agree with dbFetch() up to 2^53", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 0.5), (2, NULL), (3, 2),",
    "(4, -9007199254740991), (5, 9007199254740991)"
  ))

  # dbFetch() warns about the mixed types of its later fetch
  expect_warning(
    chunks <- expect_same_chunks(con, "SELECT x FROM t ORDER BY id", c(1, -1)),
    "mixed type"
  )
  expect_equal(arrow_formats(chunks[[2]]), c(x = "g"))
})

test_that("64-bit integers keep every digit across chunks", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 9007199254740993), (2, 9007199254740991),",
    "(3, -9223372036854775807), (4, 9223372036854775807), (5, NULL),",
    "(6, 9007199254740992), (7, 1)"
  ))

  chunks <- expect_same_chunks(
    con,
    "SELECT x FROM t ORDER BY id",
    c(2, -1),
    int64 = bit64::integer64()
  )
  expect_equal(arrow_formats(chunks[[2]]), c(x = "l"))
  expect_equal(
    as.character(arrow_values(chunks[[1]], bit64::integer64())$x),
    c("9007199254740993", "9007199254740991")
  )
  expect_equal(
    as.character(arrow_values(chunks[[2]], bit64::integer64())$x),
    c("-9223372036854775807", "9223372036854775807", NA, "9007199254740992", "1")
  )
})

test_that("a column of NULL values in the first chunk takes its declared affinity", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, i INTEGER, r REAL, n NUMERIC, b BOOLEAN, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, NULL, NULL, NULL, NULL, NULL)")
  dbExecute(con, "INSERT INTO t VALUES (2, NULL, NULL, NULL, NULL, NULL)")
  dbExecute(con, "INSERT INTO t VALUES (3, 3, 3, 3, 1, 3), (4, 4.5, 4.5, 4.5, 0, 4.5)")
  formats <- c(i = "l", r = "g", n = "g", b = "g", x = "n")

  # As dbFetch() types these columns
  sql <- "SELECT i, r, n, b, x FROM t ORDER BY id"
  chunks <- expect_same_chunks(con, paste(sql, "LIMIT 2"), c(1, 1))
  for (chunk in chunks) {
    expect_equal(arrow_formats(chunk), formats)
  }

  # The later chunks keep the types
  res <- local_arrow_result(con, sql)
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 2)), formats)
  rest <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `i`: 1 value of type real truncated to int64",
    "Column `x`: 2 values of type integer or real in a column of the null type, NULL is returned"
  ))
  expect_equal(arrow_formats(rest), formats)
  values <- arrow_values(rest, bit64::integer64())
  expect_equal(as.character(values$i), c("3", "4"))
  expect_identical(values$r, c(3, 4.5))
  expect_identical(values$n, c(3, 4.5))
  expect_identical(values$b, c(1, 0))
  expect_identical(values$x, c(NA, NA))
  dbClearResult(res)

  # Also in a chunk of no rows
  chunks <- expect_same_chunks(con, paste(sql, "LIMIT 0"), -1)
  expect_equal(arrow_formats(chunks[[1]]), formats)

  # An expression has no declared type
  chunks <- expect_same_chunks(con, "SELECT i + 1 AS e FROM t LIMIT 1", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(e = "n"))
})

test_that("a column of NULL values declared as text or blob is utf8 or binary", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, s TEXT, b BLOB)")
  dbExecute(con, "INSERT INTO t VALUES (1, NULL, NULL), (2, NULL, NULL)")
  dbExecute(con, "INSERT INTO t VALUES (3, 'a', x'00'), (4, 4, 4.5)")
  formats <- c(s = "u", b = "z")

  # As dbFetch() types these columns, also in a chunk of no rows
  sql <- "SELECT s, b FROM t ORDER BY id"
  chunks <- expect_same_chunks(con, paste(sql, "LIMIT 2"), c(1, 1, 1))
  for (chunk in chunks) {
    expect_equal(arrow_formats(chunk), formats)
  }

  # The later chunks keep the types;
  # TEXT affinity stores 4 as text, and a BLOB column keeps 4.5 as a real
  res <- local_arrow_result(con, sql)
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 2)), formats)
  rest <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `b`: 1 value of type real converted to binary"
  )
  expect_valid_chunk(rest)
  expect_equal(arrow_formats(rest), formats)
  expect_identical(
    arrow_values(rest),
    data.frame(s = c("a", "4"), b = blob::blob(as.raw(0), charToRaw("4.5")))
  )
})

test_that("each execution decides its own types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, x)")
  dbExecute(con, "INSERT INTO t VALUES (1, 1), (2, 2.5), (3, NULL)")
  res <- local_arrow_result(con, "SELECT x FROM t WHERE id >= ? ORDER BY id")

  # The first chunk fixes int64, which truncates the real
  dbBind(res, list(1L))
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(x = "l"))
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `x`: 1 value of type real truncated to int64"
  )
  expect_equal(arrow_values(chunk)$x, c(2, NA))

  dbBind(res, list(2L))
  chunk <- fetch_arrow_chunk(res, 1)
  expect_equal(arrow_formats(chunk), c(x = "g"))
  expect_equal(arrow_values(chunk)$x, 2.5)

  # Also when the first chunk of the execution has only NULL values
  dbBind(res, list(3L))
  expect_equal(arrow_formats(fetch_arrow_chunk(res)), c(x = "n"))

  dbBind(res, list(1L))
  expect_equal(arrow_formats(fetch_arrow_chunk(res)), c(x = "g"))
})
