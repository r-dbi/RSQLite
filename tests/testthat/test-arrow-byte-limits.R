# Where an Arrow chunk ends before `n` rows:
# before a row whose text or blobs would take a utf8 or binary column beyond
# the 2^31 - 1 bytes that the 32-bit offsets of these types address,
# see SqliteArrowChunkSink::takes_row().
# The tests lower the limit for their result with result_set_arrow_max_bytes().

test_that("a chunk ends before the row that would take a column beyond the limit", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # A first row takes all 150 bytes of the limit, as do 60 and 90,
  # a value of no bytes fits a full column,
  # and the row whose value would go beyond them starts the next chunk
  sizes <- c(150, 0, 60, 90, 1, 150, 75, 75, 1)
  write_sized_table(con, sizes)

  for (column in c("s", "b")) {
    sql <- paste("SELECT", column, "FROM t ORDER BY i")
    # The limit ends a chunk before `n` rows, or `n` before the limit
    cases <- list(
      list(n = -1, lengths = c(2, 2, 1, 1, 2, 1)),
      list(n = 3, lengths = c(2, 2, 1, 1, 2, 1)),
      list(n = 1, lengths = rep(1, 9))
    )
    for (case in cases) {
      info <- paste(column, case$n)
      res <- local_limited_result(con, sql, 150)
      chunks <- fetch_arrow_chunks(res, case$n)
      expect_equal(chunk_lengths(chunks), case$lengths, info = info)
      expect_equal(dbGetRowCount(res), 9, info = info)
      # No row is lost or repeated
      values <- lapply(chunks, function(chunk) arrow_values(chunk)[[column]])
      values <- if (column == "s") {
        nchar(unlist(values))
      } else {
        lengths(do.call(c, values))
      }
      expect_equal(values, sizes, info = info)
      dbClearResult(res)
    }
  }
})

test_that("each text or blob column ends a chunk, numbers count as their text", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (i INTEGER, s, b, x)")
  # 10 bytes per column; the bytes of each column after its row in comments
  dbExecute(con, paste(
    "INSERT INTO t VALUES",
    # s 4, b 5
    "(1, 'aaaa', x'0102030405', 1.5),",
    # s 4, b 10
    "(2, NULL, x'0102030405', NULL),",
    # s 10, b 10
    "(3, 'bbbbbb', NULL, 2),",
    # b 11 starts the second chunk: b 1
    "(4, NULL, x'01', 3),",
    # s 8 as the text of the integer, b 1
    "(5, 12345678, x'', 4.5),",
    # s 11 starts the third chunk: s 3
    "(6, 123, NULL, NULL),",
    # s 3, as text that isn't valid UTF-8 is NULL
    "(7, CAST(x'ff' || zeroblob(2) AS TEXT), NULL, 7),",
    # s 9
    "(8, 'cccccc', NULL, NULL),",
    # s 12 as the text of the real starts the fourth chunk
    "(9, 1.5, x'02', 9)"
  ))
  res <- local_limited_result(con, "SELECT s, b, x FROM t ORDER BY i", 10)

  chunks <- fetch_arrow_chunks(res, quiet = TRUE)
  expect_equal(chunk_lengths(chunks), c(3, 2, 3, 1))
  values <- do.call(rbind, lapply(chunks, arrow_values))
  expect_identical(
    values$s,
    c("aaaa", NA, "bbbbbb", NA, "12345678", "123", NA, "cccccc", "1.5")
  )
  expect_identical(values$b, blob::blob(
    as.raw(1:5), as.raw(1:5), NULL, as.raw(1), raw(), NULL, NULL, NULL, as.raw(2)
  ))
  expect_equal(values$x, c(1.5, NA, 2, 3, 4.5, NA, 7, NA, 9))
})

test_that("a value beyond the limit on its own fails after the rows before it", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # 10 bytes are exactly at the limit, 11 beyond it
  write_sized_table(con, c(4, 10, 11, 1))
  res <- local_limited_result(con, "SELECT s, b FROM t ORDER BY i", 10)

  expect_equal(fetch_arrow_chunk(res)$length, 1)
  chunk <- fetch_arrow_chunk(res)
  expect_equal(nchar(arrow_values(chunk)$s), 10)
  expect_false(dbHasCompleted(res))
  expect_error(
    fetch_arrow_chunk(res),
    paste(
      "Column `s`: a value of 11 bytes exceeds the limit of 10 bytes",
      "per column of an Arrow chunk."
    ),
    fixed = TRUE
  )
  # As any error of an Arrow fetch, it ends the execution: later fetches fail too
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2)
  expect_error(fetch_arrow_chunk(res), "exceeds the limit")
  dbClearResult(res)

  # Also in the first row of a result, and in a binary column
  res <- local_limited_result(con, "SELECT b FROM t WHERE i = 3", 10)
  expect_error(
    fetch_arrow_chunk(res),
    "Column `b`: a value of 11 bytes exceeds the limit of 10 bytes",
    fixed = TRUE
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0)
})

test_that("a value beyond the limit on its own fails also in a column of NULLs", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # Without a declared type, a first chunk of only NULL fixes the null type
  sql <- paste(
    "SELECT NULL AS a UNION ALL SELECT 'toolongvalue' UNION ALL SELECT 'ok'"
  )
  message <- "Column `a`: a value of 12 bytes exceeds the limit of 5 bytes"

  # The first chunk ends before the value, the second fails with it
  for (n in c(-1, 1)) {
    res <- local_limited_result(con, sql, 5)
    chunk <- fetch_arrow_chunk(res, n)
    expect_equal(chunk$length, 1, info = n)
    expect_equal(arrow_formats(chunk), c(a = "n"), info = n)
    expect_error(fetch_arrow_chunk(res), message, fixed = TRUE)
    expect_false(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 1)
    dbClearResult(res)
  }

  # The same for a blob
  res <- local_limited_result(
    con,
    "SELECT NULL AS a UNION ALL SELECT zeroblob(6)",
    5
  )
  expect_equal(fetch_arrow_chunk(res)$length, 1)
  expect_error(
    fetch_arrow_chunk(res),
    "Column `a`: a value of 6 bytes exceeds the limit of 5 bytes",
    fixed = TRUE
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 1)
})

test_that("text beyond the limit on its own fails also if it isn't valid UTF-8", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  value <- "CAST(x'ffffffffffffff' AS TEXT)"
  message <- "Column `a`: a value of 7 bytes exceeds the limit of 5 bytes"

  # In an undecided column, at the start of a result and after a NULL
  for (sql in c(
    paste("SELECT", value, "AS a"),
    paste("SELECT NULL AS a UNION ALL SELECT", value)
  )) {
    res <- local_limited_result(con, sql, 5)
    expect_error(
      while (!dbHasCompleted(res)) fetch_arrow_chunk(res),
      message,
      fixed = TRUE
    )
    expect_false(dbHasCompleted(res))
    dbClearResult(res)
  }

  # In a utf8 column, after a valid value,
  # and in a column of the null type after a first chunk of one NULL
  for (sql in c(
    paste("SELECT 'a' AS a UNION ALL SELECT", value),
    paste("SELECT NULL AS a UNION ALL SELECT", value)
  )) {
    res <- local_limited_result(con, sql, 5)
    expect_equal(fetch_arrow_chunk(res, 1)$length, 1)
    expect_error(fetch_arrow_chunk(res), message, fixed = TRUE)
    expect_false(dbHasCompleted(res))
    expect_equal(dbGetRowCount(res), 1)
    dbClearResult(res)
  }

  # Text that isn't valid UTF-8 within the limit is NULL and adds no bytes
  res <- local_limited_result(
    con,
    "SELECT 'abcd' AS a UNION ALL SELECT CAST(x'ffff' AS TEXT)",
    5
  )
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `a`: 1 value is not valid UTF-8 or contains a NUL byte, NULL is returned"
  )
  expect_identical(arrow_values(chunk)$a, c("abcd", NA))
})

test_that("a first chunk cut by the limit fixes the types of its own rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # `s` ends the first chunk while `a` has held only NULL,
  # so `a` is of the null type, as after a first chunk of `n` rows,
  # and its later values that fit are NULL with a warning
  res <- local_limited_result(
    con,
    paste(
      "SELECT NULL AS a, 'xxxx' AS s",
      "UNION ALL SELECT 'hello', 'yyyy' UNION ALL SELECT 'w', 'z'"
    ),
    5
  )
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_equal(arrow_formats(chunk), c(a = "n", s = "u"))
  expect_identical(arrow_values(chunk)$s, "xxxx")
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `a`: 2 values of type text in a column of the null type, NULL is returned"
  )
  expect_identical(arrow_values(chunk)$a, c(NA, NA))
  expect_identical(arrow_values(chunk)$s, c("yyyy", "z"))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 3)
})

test_that("a chunk ended by the limit leaves the read-ahead to the next one", {
  skip_if_not_installed("nanoarrow")
  # The step to row 5 fails, after four rows of three bytes
  con <- local_json_error_at_5()
  sql <- "SELECT json(v) AS j FROM t1"

  # The limit ends the first chunk at row 3, which the fetch has stepped to.
  # The second chunk is full with two rows: its step past them only reads
  # ahead, and keeps the error for the next fetch.
  res <- local_limited_result(con, sql, 6)
  expect_identical(arrow_values(fetch_arrow_chunk(res))$j, c("[1]", "[2]"))
  expect_false(dbHasCompleted(res))
  expect_identical(arrow_values(fetch_arrow_chunk(res, 2))$j, c("[3]", "[4]"))
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4)
  expect_error(fetch_arrow_chunk(res), "malformed JSON")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4)
  dbClearResult(res)

  # A chunk that asks for more rows steps to row 5 and fails with it:
  # rows 3 and 4 are lost, and not counted
  res <- local_limited_result(con, sql, 6)
  fetch_arrow_chunk(res)
  expect_error(fetch_arrow_chunk(res), "malformed JSON")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 2)
})

test_that("a chunk full by its rows keeps a refused parameter for the next one", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  connection_limit_length(con@ptr, 30L)
  res <- local_limited_result(con, "SELECT ? AS s", 6)

  # The limit ends the first chunk before the third parameter set.
  # The second chunk is full with it: its step past it only reads ahead,
  # and keeps SQLite's refusal of the fourth set for the next fetch.
  dbBind(res, list(c("aaa", "bbb", "ccc", strrep("d", 31))))
  expect_identical(arrow_values(fetch_arrow_chunk(res))$s, c("aaa", "bbb"))
  expect_identical(arrow_values(fetch_arrow_chunk(res, 1))$s, "ccc")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 3)
  expect_error(fetch_arrow_chunk(res), "string or blob too big")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 3)
  expect_error(fetch_arrow_chunk(res), "string or blob too big")

  dbBind(res, list("e"))
  expect_identical(arrow_values(fetch_arrow_chunk(res))$s, "e")
  expect_true(dbHasCompleted(res))
})

test_that("a row that a chunk doesn't take keeps its storage class", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (i INTEGER, s)")
  dbExecute(con, "INSERT INTO t VALUES (1, 'a'), (2, 12), (3, x'63'), (4, 'd')")
  res <- local_limited_result(con, "SELECT s FROM t ORDER BY i", 2)

  # The integer of row 2 takes `s` to 3 bytes as text,
  # which the check of the limit reads it as
  chunk <- expect_warnings(fetch_arrow_chunk(res))
  expect_identical(arrow_values(chunk)$s, "a")
  # dbColumnInfo() reads the row without converting it
  expect_identical(dbColumnInfo(res)$name, "s")
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `s`: 1 value of type integer converted to utf8"
  )
  expect_identical(arrow_values(chunk)$s, "12")
  chunk <- expect_warnings(
    fetch_arrow_chunk(res),
    "Column `s`: 1 value of type blob converted to utf8"
  )
  expect_identical(arrow_values(chunk)$s, c("c", "d"))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 4)
})

test_that("a chunk ended by the limit and kept comes whole before the next row", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (i INTEGER, s)")
  dbExecute(con, "INSERT INTO t VALUES (1, 'a'), (2, 4), (3, 'ccccccccc')")
  res <- local_limited_result(con, "SELECT s FROM t ORDER BY i", 10)
  withr::local_options(warn = 2)

  # Row 3 would take `s` to 11 bytes, and starts the next chunk
  expect_error(fetch_arrow_chunk(res), "converted to utf8")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 0)

  # Kept whole, whatever `n`, and without warning again
  chunk <- expect_warnings(fetch_arrow_chunk(res, 1))
  expect_identical(arrow_values(chunk)$s, c("a", "4"))
  expect_equal(dbGetRowCount(res), 2)
  chunk <- expect_warnings(fetch_arrow_chunk(res, 1))
  expect_identical(arrow_values(chunk)$s, "ccccccccc")
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowCount(res), 3)
})

test_that("dbBind() starts anew after a row that a chunk doesn't take", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (g INTEGER, i INTEGER, s)")
  dbExecute(con, paste(
    "INSERT INTO t VALUES (1, 1, 'aaaaaaaa'), (1, 2, 123), (1, 3, 456),",
    "(2, 1, x'01'), (2, 2, 'bbbbbbbbbb')"
  ))
  res <- local_limited_result(con, "SELECT s FROM t WHERE g = ? ORDER BY i", 10)

  # The integer of row 2 would take `s` to 11 bytes as text
  dbBind(res, list(1))
  expect_equal(fetch_arrow_chunk(res)$length, 1)

  # A new execution starts with its own first row
  dbBind(res, list(2))
  expect_equal(dbGetRowCount(res), 0)
  chunks <- fetch_arrow_chunks(res, quiet = TRUE)
  expect_equal(chunk_lengths(chunks), c(1, 1))
  expect_equal(arrow_formats(chunks[[1]]), c(s = "z"))
  expect_identical(
    arrow_values(chunks[[2]])$s,
    blob::blob(charToRaw("bbbbbbbbbb"))
  )
})

test_that("the limit of a test must be a whole number of bytes in range", {
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1")
  for (max_bytes in list(1.5, -1, 2^31, NA_real_)) {
    expect_error(
      result_set_arrow_max_bytes(res@ptr, max_bytes),
      "`max_bytes` must be a whole number from 0 to 2^31 - 1.",
      fixed = TRUE
    )
  }
})

test_that("chunks of blobs near 2 GiB stay within the 32-bit offsets", {
  skip_on_cran()
  # Off unless the variable is true, which the GitHub Actions checks of this
  # repository set in .github/workflows/custom/after-install
  skip_if_not(
    identical(Sys.getenv("RSQLITE_TEST_LARGE_ARROW"), "true"),
    "Needs about 2.5 GB of memory, set RSQLITE_TEST_LARGE_ARROW=true to run"
  )
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # 1e9 + 1.2e9 bytes would go beyond 2^31 - 1, 1.2e9 + 1 don't
  res <- local_arrow_result(con, paste(
    "SELECT zeroblob(1000000000) AS b",
    "UNION ALL SELECT zeroblob(1200000000) UNION ALL SELECT zeroblob(1)"
  ))

  lengths <- numeric()
  while (!dbHasCompleted(res)) {
    chunk <- fetch_arrow_chunk(res)
    lengths <- c(lengths, chunk$length)
    # Released at once, so that the chunks don't add up
    nanoarrow::nanoarrow_pointer_release(chunk)
  }
  expect_equal(lengths, c(1, 2))
})
