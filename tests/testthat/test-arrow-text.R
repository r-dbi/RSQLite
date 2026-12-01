# Arrow arrays built from the text and blob columns of a result,
# see src/SqliteArrowColumn.h.
# Where the rules agree, chunks are compared with dbFetch() on a separate result.

test_that("text and blob columns become utf8 and binary", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, s TEXT, b BLOB, x)")
  dbExecute(con, paste0(
    "INSERT INTO t VALUES (1, NULL, NULL, NULL), (2, 'a', x'00ff', ''), ",
    "(3, '', x'', 'Grüße, 日本'), ",
    "(4, 'Grüße, 日本', zeroblob(0), NULL), ",
    "(5, NULL, x'61', '\U0001f600')"
  ))

  chunks <- expect_same_chunks(con, "SELECT s, b, x FROM t ORDER BY id", -1)
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u", b = "z", x = "u"))
  values <- arrow_values(chunks[[1]])
  expect_identical(
    values$s,
    c(NA, "a", "", "Grüße, 日本", NA)
  )
  expect_identical(
    values$b,
    blob::blob(NULL, as.raw(c(0, 255)), raw(), raw(), charToRaw("a"))
  )
  expect_identical(
    values$x,
    c(NA, "", "Grüße, 日本", NA, "\U0001f600")
  )

  # Empty strings and blobs are values, not NULL
  expect_equal(chunks[[1]]$children$s$null_count, 2L)
  expect_equal(chunks[[1]]$children$b$null_count, 1L)
})

test_that("numbers in a utf8 column are the text that SQLite renders", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  values <- c(
    "'a'", "1", "-2", "9223372036854775807", "-9223372036854775808",
    "1.0", "-2.5", "0.1", "1e300", "-1e-5", "1e15", "1e16", "123456.789",
    "1e999", "x'62'"
  )
  sql <- paste(
    "SELECT column1 AS s FROM (VALUES",
    paste0("(", values, ")", collapse = ", "),
    ")"
  )

  # As dbFetch() reads them
  chunks <- expect_same_chunks(con, sql, -1, mixed = TRUE)
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u"))
  expect_identical(
    arrow_values(chunks[[1]])$s,
    c(
      "a", "1", "-2", "9223372036854775807", "-9223372036854775808",
      "1.0", "-2.5", "0.1", "1.0e+300", "-1.0e-05", "1000000000000000.0",
      "10000000000000000.0",
      "123456.789", "Inf", "b"
    )
  )
})

test_that("text and numbers in a binary column are the bytes of their text", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, b)")
  dbExecute(con, paste0(
    "INSERT INTO t VALUES (1, NULL), (2, x'00ff'), (3, 'Grüße'), ",
    "(4, 3), (5, 4.5), (6, ''), (7, x'')"
  ))

  chunks <- expect_same_chunks(
    con,
    "SELECT b FROM t ORDER BY id",
    -1,
    mixed = TRUE
  )
  expect_equal(arrow_formats(chunks[[1]]), c(b = "z"))
  expect_identical(
    arrow_values(chunks[[1]])$b,
    blob::blob(
      NULL,
      as.raw(c(0, 255)),
      charToRaw("Grüße"),
      charToRaw("3"),
      charToRaw("4.5"),
      raw(),
      raw()
    )
  )
})

test_that("blobs in a utf8 column keep their bytes", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, s)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 'a'), (2, x'62'), (3, x''), (4, x'c3a9'), (5, NULL)"
  ))

  chunks <- expect_same_chunks(
    con,
    "SELECT s FROM t ORDER BY id",
    -1,
    mixed = TRUE
  )
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u"))
  expect_identical(arrow_values(chunks[[1]])$s, c("a", "b", "", "é", NA))
})

test_that("text and blobs in int64 and double columns as SQLite reads them", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, i, r)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 1, 1.5), (2, '2', '2.5'),",
    "(3, ' 3x', x'332e35'), (4, x'34', 'abc'), (5, 'abc', NULL),",
    "(6, '1e3', '1e3'), (7, '', x'')"
  ))

  # As dbFetch() and CAST() read them
  chunks <- expect_same_chunks(
    con,
    "SELECT i, r FROM t ORDER BY id",
    -1,
    mixed = TRUE
  )
  expect_equal(arrow_formats(chunks[[1]]), c(i = "l", r = "g"))
  expect_identical(arrow_values(chunks[[1]])$i, c(1, 2, 3, 4, 0, 1, 0))
  expect_identical(
    arrow_values(chunks[[1]])$r,
    c(1.5, 2.5, 3.5, 0, NA, 1000, 0)
  )
  expect_identical(
    arrow_values(chunks[[1]])$r,
    dbGetQuery(con, "SELECT CAST(r AS REAL) AS r FROM t ORDER BY id")$r
  )

  # NULL where SQLite would saturate the leading integer of text or a blob,
  # as for a real beyond the range of int64
  dbExecute(con, "CREATE TABLE u (id INTEGER, i)")
  dbExecute(con, paste(
    "INSERT INTO u VALUES (1, 1), (2, '9223372036854775807'),",
    "(3, '9223372036854775808'), (4, ' -9223372036854775808'),",
    "(5, '-9223372036854775809'), (6, '000000000000000000000000000012'),",
    "(7, x'3939393939393939393939393939393939393939'), (8, '+12e300'),",
    "(9, ' ' || char(9) || '99999999999999999999'),",
    "(10, '+9223372036854775808'), (11, char(10) || '+9223372036854775807')"
  ))
  res <- local_arrow_result(con, "SELECT i FROM u ORDER BY id")
  chunk <- fetch_arrow_chunk(res)
  expect_valid_chunk(chunk)
  expect_equal(arrow_formats(chunk), c(i = "l"))
  expect_equal(
    as.character(arrow_values(chunk, bit64::integer64())$i),
    # bit64 takes the smallest int64 for NA, the array holds it as a value
    c(
      "1", "9223372036854775807", NA, NA, NA, "12", NA, "12", NA, NA,
      "9223372036854775807"
    )
  )
  expect_equal(chunk$children$i$null_count, 5L)
})

test_that("text in an int64 column that a later real widens reads as a real", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  values <- c(
    "1", "'2.5'", "'99999999999999999999'",
    paste0("x'2d", strrep("39", 22), "'"), "3.5", "NULL", "'abc'"
  )
  expected <- c(1, 2.5, 1e20, -1e22, 3.5, NA, 0)

  # The same values in any order of the rows, as CAST(x AS REAL) reads them
  for (order in list(1:7, c(5, 1:4, 6:7), c(1, 2, 6, 5, 3, 4, 7))) {
    sql <- paste(
      "SELECT column1 AS x FROM (VALUES",
      paste0("(", values[order], ")", collapse = ", "),
      ")"
    )
    cast <- sub("column1 AS x", "CAST(column1 AS REAL) AS x", sql)
    expect_identical(dbGetQuery(con, cast)$x, expected[order])

    res <- local_arrow_result(con, sql)
    chunk <- fetch_arrow_chunk(res)
    expect_valid_chunk(chunk)
    expect_equal(arrow_formats(chunk), c(x = "g"))
    expect_identical(arrow_values(chunk)$x, expected[order])
    dbClearResult(res)
  }

  # Once the first chunk has fixed the type, text keeps its integer reading
  res <- local_arrow_result(
    con,
    "SELECT column1 AS x FROM (VALUES (1), ('2.5'), (3.5))"
  )
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(x = "l"))
  expect_identical(arrow_values(fetch_arrow_chunk(res))$x, c(2, 3))
})

test_that("later chunks convert text, blobs and numbers to the types of the first", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, s, b, t TEXT, z BLOB, i, r, n)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 'a', x'00', NULL, NULL, 1, 1.5, NULL),",
    "(2, 2, 'text', x'6869', 3.5, '7', '0.25', 'x'),",
    "(3, x'c3a9', 4, 5, 'q', x'38', x'2d31', x'00'),",
    "(4, 0.5, '', '', x'', 'abc', 'abc', 1)"
  ))
  res <- local_arrow_result(con, "SELECT s, b, t, z, i, r, n FROM t ORDER BY id")

  first <- fetch_arrow_chunk(res, 1)
  formats <- c(s = "u", b = "z", t = "u", z = "z", i = "l", r = "g", n = "n")
  expect_equal(arrow_formats(first), formats)

  rest <- fetch_arrow_chunk(res)
  expect_valid_chunk(rest)
  expect_equal(arrow_formats(rest), formats)
  expect_identical(
    arrow_values(rest, bit64::integer64()),
    data.frame(
      s = c("2", "\u00e9", "0.5"),
      b = blob::blob(charToRaw("text"), charToRaw("4"), raw()),
      # TEXT affinity stores 5 as text
      t = c("hi", "5", ""),
      z = blob::blob(charToRaw("3.5"), charToRaw("q"), raw()),
      i = bit64::as.integer64(c(7, 8, 0)),
      r = c(0.25, -1, 0),
      n = NA
    )
  )
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4L)
})

test_that("long text and blobs are read whole", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  set.seed(20261201)
  data <- data.frame(id = 1:4)
  data$s <- c(
    strrep("x", 100000),
    strrep("é日", 200000),
    "",
    paste(rep("aé", 3000), collapse = "")
  )
  data$b <- blob::blob(
    as.raw(sample(0:255, 2e6, replace = TRUE)),
    raw(),
    as.raw(1:255),
    as.raw(sample(0:255, 70000, replace = TRUE))
  )
  dbWriteTable(con, "t", data)

  sql <- "SELECT s, b FROM t ORDER BY id"
  for (ns in list(-1, c(1, 1, 1, 1, 1), c(3, 2))) {
    expect_same_chunks(con, sql, ns)
  }
})

test_that("chunks of text and blobs end where dbFetch() ends", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  id <- 1:7
  s <- strrep("é", id * 100)
  s[id %% 4 == 1] <- NA
  b <- lapply(id, function(i) if (i %% 3 != 1) as.raw(rep(i, i * 50)))
  dbWriteTable(con, "t", data.frame(id, s, b = blob::as_blob(b)))
  sql <- "SELECT s, b FROM t ORDER BY id"

  # Each vector gives the chunks of one result, up to one past its end;
  # the row stepped past a full chunk starts the next one
  for (ns in list(rep(1, 8), c(2, 2, 2, 2), c(3, 4, 1), c(7, 1), c(-1, -1))) {
    chunks <- expect_same_chunks(con, sql, ns)
    for (chunk in chunks) {
      expect_equal(arrow_formats(chunk), c(s = "u", b = "z"))
    }
  }
})

test_that("mixed storage classes across chunks agree with dbFetch()", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (id INTEGER, s, b)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 'a', x'01'), (2, 2, 'two'), (3, 'c', x'03'),",
    "(4, x'c3a9', 3.25), (5, 'e', x''), (6, -0.5, -5), (7, '', x'07'),",
    "(8, NULL, NULL)"
  ))

  # dbFetch() types each fetch by its first values, which are text and blobs
  # at the start of each chunk here, so that both read the others as text
  for (ns in list(-1, c(2, 2, 2, -1), c(4, -1), c(2, 4, 3))) {
    chunks <- expect_same_chunks(
      con,
      "SELECT s, b FROM t ORDER BY id",
      ns,
      mixed = TRUE
    )
    for (chunk in chunks) {
      expect_equal(arrow_formats(chunk), c(s = "u", b = "z"))
    }
  }
})
