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
  chunks <- expect_same_chunks(
    con,
    sql,
    -1,
    mixed = TRUE,
    warnings = "Column `s`: 14 values of type integer, real or blob converted to utf8"
  )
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
    mixed = TRUE,
    warnings = "Column `b`: 4 values of type integer, real or text converted to binary"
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
    mixed = TRUE,
    warnings = "Column `s`: 3 values of type blob converted to utf8"
  )
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u"))
  expect_identical(arrow_values(chunks[[1]])$s, c("a", "b", "", "é", NA))
})

test_that("text and blobs that aren't valid UTF-8 are NULL in a utf8 column", {
  skip_if_not_installed("nanoarrow")
  con <- local_utf8_check_con()
  ascii <- strrep("61", 20)
  hex <- c(
    "61", "ff", "c3", "c0af", "eda080", "f4908080",
    paste0(ascii, "ff", ascii), paste0(ascii, "e282"),
    "c3a9", paste0(ascii, "f09f9880", ascii)
  )
  dbWriteTable(con, "t", data.frame(id = seq_along(hex), h = hex))
  bytes <- dbGetQuery(con, "SELECT unhex(h) AS b FROM t ORDER BY id")$b
  valid <- c(TRUE, rep(FALSE, 7), TRUE, TRUE)
  expected <- rep(NA_character_, length(hex))
  expected[valid] <- vapply(bytes[valid], rawToChar, character(1))
  Encoding(expected) <- "UTF-8"

  # Text cast from blobs, and blobs after text, in a utf8 column,
  # as dbFetch() reads them with check_utf8 = TRUE
  sql <- paste(
    "SELECT CAST(unhex(h) AS TEXT) AS s, iif(id = 1, 'a', unhex(h)) AS b",
    "FROM t ORDER BY id"
  )
  invalid <- function(column, n) {
    paste0(
      "Column `", column, "`: ", n,
      " values are not valid UTF-8 or contain NUL bytes, NULL is returned"
    )
  }
  chunks <- expect_same_chunks(
    con,
    sql,
    -1,
    mixed = TRUE,
    invalid_utf8 = TRUE,
    warnings = c(
      invalid("s", 7),
      "Column `b`: 2 values of type blob converted to utf8",
      invalid("b", 7)
    )
  )
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u", b = "u"))
  expect_identical(
    arrow_values(chunks[[1]]),
    data.frame(s = expected, b = expected)
  )
  # Also in later chunks, which start with such values
  expect_same_chunks(
    con,
    sql,
    c(3, 3, -1),
    mixed = TRUE,
    invalid_utf8 = TRUE,
    warnings = c(
      invalid("s", 2), invalid("b", 2),
      invalid("s", 3), invalid("b", 3),
      invalid("s", 2),
      "Column `b`: 2 values of type blob converted to utf8",
      invalid("b", 2)
    )
  )

  # A binary column keeps the bytes of text as they are
  chunks <- expect_same_chunks(
    con,
    paste(
      "SELECT unhex(h) AS b, iif(id = 1, x'61', CAST(unhex(h) AS TEXT)) AS s",
      "FROM t ORDER BY id"
    ),
    -1,
    mixed = TRUE,
    warnings = "Column `s`: 9 values of type text converted to binary"
  )
  expect_equal(arrow_formats(chunks[[1]]), c(b = "z", s = "z"))
  expect_identical(
    arrow_values(chunks[[1]]),
    data.frame(b = blob::as_blob(bytes), s = blob::as_blob(bytes))
  )
})

test_that("text and blobs with a NUL byte are NULL in a utf8 column", {
  skip_if_not_installed("nanoarrow")
  con <- local_utf8_check_con()
  values <- "(x'610062'), (x'6100'), (x'0061'), (x'00')"

  # Text, text cast from blobs, and blobs after text
  sqls <- c(
    "SELECT 'a' || char(0) || 'b' AS s",
    paste("SELECT CAST(column1 AS TEXT) AS s FROM (VALUES", values, ")"),
    paste("SELECT column1 AS s FROM (VALUES ('a'),", values, ")")
  )
  expected <- list(NA_character_, rep(NA_character_, 4), c("a", rep(NA, 4)))
  warnings <- c(
    "Column `s`: 1 value is not valid UTF-8 or contains a NUL byte, NULL is returned",
    rep("Column `s`: 4 values are not valid UTF-8 or contain NUL bytes, NULL is returned", 2)
  )
  for (i in seq_along(sqls)) {
    chunks <- expect_same_chunks(
      con,
      sqls[[i]],
      -1,
      mixed = TRUE,
      invalid_utf8 = TRUE,
      warnings = warnings[[i]]
    )
    expect_equal(arrow_formats(chunks[[1]]), c(s = "u"), info = sqls[[i]])
    expect_identical(
      arrow_values(chunks[[1]])$s,
      expected[[i]],
      info = sqls[[i]]
    )
  }

  # A binary column keeps all bytes
  res <- local_arrow_result(con, paste(
    "SELECT column1 AS b FROM",
    "(VALUES (x'00'), (CAST(x'610062' AS TEXT)), (CAST(x'0061' AS TEXT)))"
  ))
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `b`: 2 values of type text converted to binary"
  )
  expect_valid_chunk(chunk)
  expect_identical(
    arrow_values(chunk)$b,
    blob::blob(as.raw(0), as.raw(c(0x61, 0, 0x62)), as.raw(c(0, 0x61)))
  )
})

test_that("a utf8 column agrees with check_utf8 = TRUE on random bytes", {
  skip_if_not_installed("nanoarrow")
  withr::local_seed(20261201)
  con <- local_utf8_check_con()
  bytes <- as.raw(c(
    0x00, 0x20:0x7e, 0x80:0xbf, 0xc2, 0xc3, 0xe2, 0xed, 0xf0, 0xf4, 0xff
  ))
  prob <- c(1, rep(30, 95), rep(2, 64), 5, 5, 5, 2, 3, 2, 1)
  values <- lapply(
    sample(0:20, 500, replace = TRUE),
    function(n) sample(bytes, n, replace = TRUE, prob = prob)
  )
  dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, b BLOB)")
  dbExecute(
    con,
    "INSERT INTO t (b) VALUES (?)",
    params = list(blob::as_blob(values))
  )

  # Text and blobs alternate after a first value of text
  chunks <- expect_same_chunks(
    con,
    paste(
      "SELECT iif(id % 2 = 1, CAST(b AS TEXT), b) AS s",
      "FROM t ORDER BY id"
    ),
    -1,
    mixed = TRUE,
    invalid_utf8 = TRUE,
    warnings = c(
      "Column `s`: 157 values of type blob converted to utf8",
      "Column `s`: 168 values are not valid UTF-8 or contain NUL bytes, NULL is returned"
    )
  )
  expect_equal(arrow_formats(chunks[[1]]), c(s = "u"))
  valid <- utf8_reference(values)
  expect_true(any(valid))
  expect_true(any(!valid))
  expect_identical(is.na(arrow_values(chunks[[1]])$s), !valid)
})

test_that("a UTF-16 database gives text as UTF-8 and blobs as their bytes", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  text <- c(
    "abc", "Grüße, 日本", "\U0001f600", "", strrep("é日", 100000)
  )
  # 'a' and a lone surrogate at the end, in the order of bytes of each encoding
  lone <- c(`UTF-16le` = "x'610000d8'", `UTF-16be` = "x'0061d800'")

  for (encoding in names(lone)) {
    con <- local_utf8_check_con(encoding = encoding)
    expect_equal(dbGetQuery(con, "PRAGMA encoding")$encoding, encoding)
    dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT)")
    dbExecute(con, "INSERT INTO t (s) VALUES (?)", params = list(text))

    # Text as UTF-8, also in a binary column, with its UTF-8 bytes
    sql <- "SELECT s, iif(id = 1, x'00ff', s) AS b FROM t ORDER BY id"
    chunks <- expect_same_chunks(
      con,
      sql,
      -1,
      mixed = TRUE,
      warnings = "Column `b`: 4 values of type text converted to binary"
    )
    expect_equal(arrow_formats(chunks[[1]]), c(s = "u", b = "z"))
    values <- arrow_values(chunks[[1]])
    expect_identical(values$s, text, info = encoding)
    expect_identical(
      values$b,
      blob::as_blob(c(list(as.raw(c(0, 255))), lapply(text[-1], charToRaw))),
      info = encoding
    )
    for (ns in list(c(1, 1, 1, 1, 1, 1), c(2, 2, 2))) {
      expect_same_chunks(con, "SELECT s FROM t ORDER BY id", ns)
    }

    # Blobs keep their bytes in a utf8 column;
    # a lone surrogate at the end of the text and a NUL character make it NULL
    sql <- paste0(
      "SELECT column1 AS x FROM (VALUES ('a'), (x'6162'), (x'c3a9'), ",
      "(x'ff'), (CAST(", lone[[encoding]], " AS TEXT)), ",
      "('a' || char(0) || 'b'), (12), (1.5), ('é'))"
    )
    chunks <- expect_same_chunks(
      con,
      sql,
      -1,
      mixed = TRUE,
      invalid_utf8 = TRUE,
      warnings = c(
        "Column `x`: 4 values of type integer, real or blob converted to utf8",
        "Column `x`: 3 values are not valid UTF-8 or contain NUL bytes, NULL is returned"
      )
    )
    expect_identical(
      arrow_values(chunks[[1]])$x,
      c("a", "ab", "é", NA, NA, NA, "12", "1.5", "é"),
      info = encoding
    )

    # Text and blobs of UTF-16 digits in int64 and double columns,
    # as SQLite reads them
    digits <- c("12", " 3.5x", "9223372036854775808", "abc", "1e3")
    dbExecute(con, "CREATE TABLE u (id INTEGER PRIMARY KEY, v TEXT)")
    dbExecute(con, "INSERT INTO u (v) VALUES (?)", params = list(digits))
    cast <- dbGetQuery(con, "SELECT CAST(v AS REAL) AS r FROM u ORDER BY id")$r
    expect_identical(cast, c(12, 3.5, 9223372036854775808, 0, 1000))
    res <- local_arrow_result(con, paste(
      "SELECT 0 AS id, 1 AS i, 1 AS ib, 1.5 AS r, 1.5 AS rb UNION ALL",
      "SELECT id, v, CAST(v AS BLOB), v, CAST(v AS BLOB) FROM u ORDER BY id"
    ))
    chunk <- expect_warnings(fetch_arrow_chunk(res), c(
      "Column `i`: 4 values of type text converted to int64",
      "Column `i`: 1 value of type text out of the range of int64, NULL is returned",
      "Column `ib`: 4 values of type blob converted to int64",
      "Column `ib`: 1 value of type blob out of the range of int64, NULL is returned",
      "Column `r`: 5 values of type text converted to double",
      "Column `rb`: 5 values of type blob converted to double"
    ))
    expect_valid_chunk(chunk)
    expect_equal(
      arrow_formats(chunk),
      c(id = "l", i = "l", ib = "l", r = "g", rb = "g")
    )
    values <- arrow_values(chunk, bit64::integer64())
    i <- c("1", "12", "3", NA, "0", "1")
    expect_identical(as.character(values$i), i, info = encoding)
    expect_identical(as.character(values$ib), i, info = encoding)
    expect_identical(values$r, c(1.5, cast), info = encoding)
    expect_identical(values$rb, c(1.5, cast), info = encoding)
    dbClearResult(res)

    # A NUL character, a character beyond ASCII or a lone surrogate
    # ends the leading real, as for CAST()
    surrogate <- c(
      `UTF-16le` = "x'31002e00350000d83900'",
      `UTF-16be` = "x'0031002e0035d8000039'"
    )
    dbExecute(con, "CREATE TABLE w (id INTEGER PRIMARY KEY, v TEXT)")
    dbExecute(con, paste0(
      "INSERT INTO w (v) VALUES ('2.5' || char(0) || '9'), ('7.5\u00e99'), ",
      "('\u00e91'), ('3.25\u65e5'), (CAST(", surrogate[[encoding]], " AS TEXT))"
    ))
    cast <- dbGetQuery(con, "SELECT CAST(v AS REAL) AS r FROM w ORDER BY id")$r
    expect_identical(cast, c(2.5, 7.5, 0, 3.25, 1.5), info = encoding)
    res <- local_arrow_result(con, paste(
      "SELECT 0 AS id, 1.5 AS r, 1.5 AS rb UNION ALL",
      "SELECT id, v, CAST(v AS BLOB) FROM w ORDER BY id"
    ))
    chunk <- expect_warnings(fetch_arrow_chunk(res), c(
      "Column `r`: 5 values of type text converted to double",
      "Column `rb`: 5 values of type blob converted to double"
    ))
    values <- arrow_values(chunk)
    expect_identical(values$r, c(1.5, cast), info = encoding)
    expect_identical(values$rb, c(1.5, cast), info = encoding)
    dbClearResult(res)
  }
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
    mixed = TRUE,
    warnings = c(
      "Column `i`: 6 values of type text or blob converted to int64",
      "Column `r`: 5 values of type text or blob converted to double"
    )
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
  chunk <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `i`: 5 values of type text converted to int64",
    "Column `i`: 5 values of type text or blob out of the range of int64, NULL is returned"
  ))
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

    # Also the text whose leading integer saturated as int64
    res <- local_arrow_result(con, sql)
    chunk <- expect_warnings(
      fetch_arrow_chunk(res),
      "Column `x`: 4 values of type text or blob converted to double"
    )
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
  chunk <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `x`: 1 value of type text converted to int64",
    "Column `x`: 1 value of type real truncated to int64"
  ))
  expect_identical(arrow_values(chunk)$x, c(2, 3))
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

  rest <- expect_warnings(fetch_arrow_chunk(res), c(
    "Column `s`: 3 values of type integer, real or blob converted to utf8",
    "Column `b`: 3 values of type integer or text converted to binary",
    "Column `t`: 1 value of type blob converted to utf8",
    "Column `z`: 2 values of type real or text converted to binary",
    "Column `i`: 3 values of type text or blob converted to int64",
    "Column `r`: 3 values of type text or blob converted to double",
    "Column `n`: 3 values of type integer, text or blob in a column of the null type, NULL is returned"
  ))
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
  # at the start of each chunk here, so that both read the others as text;
  # each chunk warns about its own values
  s <- "Column `s`: %s converted to utf8"
  b <- "Column `b`: %s converted to binary"
  ns <- list(-1, c(2, 2, 2, -1), c(4, -1), c(2, 4, 3))
  warnings <- list(
    c(
      sprintf(s, "3 values of type integer, real or blob"),
      sprintf(b, "3 values of type integer, real or text")
    ),
    c(
      sprintf(s, "1 value of type integer"), sprintf(b, "1 value of type text"),
      sprintf(s, "1 value of type blob"), sprintf(b, "1 value of type real"),
      sprintf(s, "1 value of type real"), sprintf(b, "1 value of type integer")
    ),
    c(
      sprintf(s, "2 values of type integer or blob"),
      sprintf(b, "2 values of type real or text"),
      sprintf(s, "1 value of type real"), sprintf(b, "1 value of type integer")
    ),
    c(
      sprintf(s, "1 value of type integer"), sprintf(b, "1 value of type text"),
      sprintf(s, "2 values of type real or blob"),
      sprintf(b, "2 values of type integer or real")
    )
  )
  for (i in seq_along(ns)) {
    chunks <- expect_same_chunks(
      con,
      "SELECT s, b FROM t ORDER BY id",
      ns[[i]],
      mixed = TRUE,
      warnings = warnings[[i]]
    )
    for (chunk in chunks) {
      expect_equal(arrow_formats(chunk), c(s = "u", b = "z"))
    }
  }
})

# The sizes depend on how SQLite allocates, so CRAN skips this test
test_that("running out of memory while reading a real fails the chunk at once", {
  skip_on_cran()
  skip_if_not_installed("nanoarrow")
  # A UTF-16 database with a text of 4 million characters in the second row:
  # stepping to it takes 8 MB, reading it as a real takes a copy of 4 MB,
  # and converting it to UTF-8 would take 16 MB
  con <- local_arrow_con()
  dbExecute(con, "PRAGMA encoding = 'UTF-16le'")
  dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT)")
  dbExecute(
    con,
    "INSERT INTO t VALUES (1, 'a'), (2, ?), (3, 'c')",
    params = list(paste0("2.5", strrep("x", 4e6)))
  )

  # In a double column, the second row is the last of a chunk of one row,
  # whose step past it only reads ahead and would keep the error;
  # a heap limit of 2 MB above what SQLite uses fails the reading,
  # and one of 6 MB leaves room for the copy, without converting to UTF-8
  for (value in c("s", "CAST(s AS BLOB)")) {
    res <- local_arrow_result(con, paste0(
      "SELECT iif(id = 1, 1.5, ", value, ") AS x FROM t ORDER BY id"
    ))
    expect_equal(fetch_arrow_chunk(res, 1)$length, 1L)
    local({
      local_sqlite_heap_limit(2e6)
      expect_error(
        fetch_arrow_chunk(res, 1),
        "Column `x`: out of memory while reading a value.",
        fixed = TRUE,
        info = value
      )
    })
    expect_false(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 1L)
    dbClearResult(res)

    res <- local_arrow_result(con, paste0(
      "SELECT iif(id = 1, 1.5, ", value, ") AS x FROM t ORDER BY id"
    ))
    expect_equal(fetch_arrow_chunk(res, 1)$length, 1L)
    local({
      local_sqlite_heap_limit(6e6)
      chunk <- expect_warnings(
        fetch_arrow_chunk(res, 1),
        if (value == "s") {
          "Column `x`: 1 value of type text converted to double"
        } else {
          "Column `x`: 1 value of type blob converted to double"
        }
      )
      expect_identical(arrow_values(chunk)$x, 2.5, info = value)
    })
    dbClearResult(res)
  }

  # In the first chunk, an int64 column reads text also as a real,
  # for a real that may widen it later in the chunk;
  # a heap limit of 10 MB lets the step to the second row succeed,
  # and one of 16 MB leaves room for the copy as well
  sql <- "SELECT iif(id = 1, 1, s) AS x FROM t ORDER BY id"
  res <- local_arrow_result(con, sql)
  local({
    local_sqlite_heap_limit(10e6)
    expect_error(
      fetch_arrow_chunk(res, 2),
      "Column `x`: out of memory while reading a value.",
      fixed = TRUE
    )
  })
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0L)
  dbClearResult(res)

  res <- local_arrow_result(con, sql)
  local({
    local_sqlite_heap_limit(16e6)
    chunk <- expect_warnings(
      fetch_arrow_chunk(res, 2),
      "Column `x`: 1 value of type text converted to int64"
    )
    expect_identical(arrow_values(chunk)$x, c(1, 2))
  })
  dbClearResult(res)

  # A double column reads a zeroblob() as 0 without expanding it
  res <- local_arrow_result(con, paste(
    "SELECT iif(column1 = 1, 1.5, zeroblob(50000000)) AS x",
    "FROM (VALUES (1), (2), (3))"
  ))
  expect_equal(fetch_arrow_chunk(res, 1)$length, 1L)
  local({
    local_sqlite_heap_limit(16e6)
    chunk <- expect_warnings(
      fetch_arrow_chunk(res, 1),
      "Column `x`: 1 value of type blob converted to double"
    )
    expect_identical(arrow_values(chunk)$x, 0)
  })
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2L)
})

# The sizes depend on how SQLite allocates, so CRAN skips this test
test_that("an earlier failure on the connection neither fails nor hides reading a real", {
  skip_on_cran()
  skip_if_not_installed("nanoarrow")
  # A copy into the connection that runs out of memory between two fetches
  # leaves SQLITE_NOMEM as its error code,
  # and the first row of the next chunk was stepped before that
  for (encoding in c("UTF-8", "UTF-16le")) {
    for (value in c("'2.5'", "CAST('2.5' AS BLOB)")) {
      info <- paste(encoding, value)
      con <- local_arrow_con()
      dbExecute(con, paste0("PRAGMA encoding = '", encoding, "'"))
      dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, s)")
      dbExecute(con, paste0(
        "INSERT INTO t (s) VALUES (1.5), (", value, "), (", value, ")"
      ))
      src <- local_arrow_con()
      dbExecute(src, "CREATE TABLE z (a)")

      res <- local_arrow_result(con, "SELECT s AS x FROM t ORDER BY id")
      expect_identical(arrow_values(fetch_arrow_chunk(res, 1))$x, 1.5)
      local({
        local_sqlite_heap_limit(10)
        expect_error(sqliteCopyDatabase(src, con), "out of memory", info = info)
      })
      chunk <- expect_warnings(
        fetch_arrow_chunk(res),
        if (value == "'2.5'") {
          "Column `x`: 2 values of type text converted to double"
        } else {
          "Column `x`: 2 values of type blob converted to double"
        }
      )
      expect_identical(arrow_values(chunk)$x, c(2.5, 2.5), info = info)
      expect_true(dbHasCompleted(res))
      expect_equal(dbGetRowCount(res), 3L)
      dbClearResult(res)
    }

    # With that code left and the heap limit kept,
    # copying a blob of 200 kB to read it as a real runs out of memory,
    # and a chunk of one row fails at once rather than giving 0
    info <- paste(encoding, "large blob")
    con <- local_arrow_con()
    dbExecute(con, paste0("PRAGMA encoding = '", encoding, "'"))
    dbExecute(con, "CREATE TABLE t (id INTEGER PRIMARY KEY, s)")
    dbExecute(con, paste(
      "INSERT INTO t (s) VALUES (1.5),",
      "(CAST('2.5' || printf('%.*c', 200000, ' ') AS BLOB)), (3.5)"
    ))
    src <- local_arrow_con()
    dbExecute(src, "CREATE TABLE z (a)")

    res <- local_arrow_result(con, "SELECT s AS x FROM t ORDER BY id")
    expect_identical(arrow_values(fetch_arrow_chunk(res, 1))$x, 1.5)
    local({
      local_sqlite_heap_limit(10)
      expect_error(sqliteCopyDatabase(src, con), "out of memory", info = info)
      expect_error(
        fetch_arrow_chunk(res, 1),
        "Column `x`: out of memory while reading a value.",
        fixed = TRUE,
        info = info
      )
    })
    expect_false(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 1L)
    dbClearResult(res)
  }
})
