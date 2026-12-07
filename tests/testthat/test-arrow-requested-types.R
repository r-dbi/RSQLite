# Arrow chunks and streams with requested column types,
# see src/SqliteArrowColumn.h and requested_arrow_kinds() in src/result.cpp.

test_that("integer types take their smallest and largest values, NULL beyond", {
  skip_if_not_installed("nanoarrow")
  types <- list(
    int8 = list(nanoarrow::na_int8(), -2^7, 2^7 - 1),
    int16 = list(nanoarrow::na_int16(), -2^15, 2^15 - 1),
    int32 = list(nanoarrow::na_int32(), -2^31, 2^31 - 1),
    uint8 = list(nanoarrow::na_uint8(), 0, 2^8 - 1),
    uint16 = list(nanoarrow::na_uint16(), 0, 2^16 - 1),
    uint32 = list(nanoarrow::na_uint32(), 0, 2^32 - 1)
  )
  for (name in names(types)) {
    type <- types[[name]][[1]]
    min <- types[[name]][[2]]
    max <- types[[name]][[3]]
    con <- local_arrow_con()
    write_values_table(
      con,
      sprintf("%.0f", c(min, max, min - 1, max + 1, 0))
    )
    dbExecute(con, "INSERT INTO t (x) VALUES (NULL)")

    x <- fetch_requested(con, type, paste0(
      "Column `x`: 2 values of type integer out of the range of ", name,
      ", NULL is returned"
    ))
    expect_identical(
      nanoarrow::convert_array(x, double()),
      c(min, max, NA, NA, 0, NA),
      info = name
    )
  }
})

test_that("int64 and uint64 take their smallest and largest values exactly", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c(
    "-9223372036854775808", "9223372036854775807",
    "'-9223372036854775809'", "'9223372036854775808'", "NULL"
  ))
  x <- fetch_requested(con, nanoarrow::na_int64(), c(
    "Column `x`: 2 values of type text out of the range of int64, NULL is returned"
  ))
  expect_identical(
    arrow_hex64(x),
    c("8000000000000000", "7fffffffffffffff", NA, NA, NA)
  )

  # Text beyond 2^63 - 1, which SQLite saturates, is read in full;
  # the largest double below 2^64 is within the range, 2^64 is beyond it
  con <- local_arrow_con()
  write_values_table(con, c(
    "0", "9223372036854775807", "'9223372036854775808'",
    "'18446744073709551615'", "1.8446744073709550e19",
    "-1", "'18446744073709551616'", "1.8446744073709552e19", "NULL"
  ))
  x <- fetch_requested(con, nanoarrow::na_uint64(), c(
    "Column `x`: 2 values of type text converted to uint64",
    "Column `x`: 3 values of type integer, real or text out of the range of uint64, NULL is returned"
  ))
  expect_identical(arrow_hex64(x), c(
    "0000000000000000", "7fffffffffffffff", "8000000000000000",
    "ffffffffffffffff", "fffffffffffff800", NA, NA, NA, NA
  ))
})

test_that("uint64 reads text beyond 2^63 - 1 also in a UTF-16 database", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "PRAGMA encoding = 'UTF-16le'")
  write_values_table(con, c("'18446744073709551615'", "x'3138'"))
  x <- fetch_requested(con, nanoarrow::na_uint64(), c(
    "Column `x`: 2 values of type text or blob converted to uint64"
  ))
  # The blob holds "18" in UTF-8, which SQLite reads as UTF-16: no digits
  expect_identical(arrow_hex64(x), c("ffffffffffffffff", "0000000000000000"))
})

test_that("integer types truncate reals toward zero, NULL beyond their range", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c(
    "127.9", "-128.9", "-0.0", "2.0", "128.0", "-129.5", "1e999", "-1e999"
  ))
  x <- fetch_requested(con, nanoarrow::na_int8(), c(
    "Column `x`: 2 values of type real truncated to int8",
    "Column `x`: 4 values of type real out of the range of int8, NULL is returned"
  ))
  expect_identical(
    nanoarrow::convert_array(x, double()),
    c(127, -128, 0, 2, NA, NA, NA, NA)
  )

  # Into an unsigned type, -0.5 truncates to 0, -1 is beyond the range
  con <- local_arrow_con()
  write_values_table(con, c("-0.5", "255.5", "256.0", "-1.0"))
  x <- fetch_requested(con, nanoarrow::na_uint8(), c(
    "Column `x`: 2 values of type real truncated to uint8",
    "Column `x`: 2 values of type real out of the range of uint8, NULL is returned"
  ))
  expect_identical(nanoarrow::convert_array(x, double()), c(0, 255, NA, NA))

  # The largest double below 2^63 is within int64, 2^63 is beyond it
  con <- local_arrow_con()
  write_values_table(con, c("9.223372036854774784e18", "9.2233720368547758e18"))
  x <- fetch_requested(con, nanoarrow::na_int64(), c(
    "Column `x`: 1 value of type real out of the range of int64, NULL is returned"
  ))
  expect_identical(arrow_hex64(x), c("7ffffffffffffc00", NA))
})

test_that("integer types read text and blobs as their leading integer", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c(
    "'  42abc'", "x'2D37'", "'abc'", "'1e3'", "'32767'", "'32768'", "x'2D3332373639'"
  ))
  x <- fetch_requested(con, nanoarrow::na_int16(), c(
    "Column `x`: 5 values of type text or blob converted to int16",
    "Column `x`: 2 values of type text or blob out of the range of int16, NULL is returned"
  ))
  expect_identical(
    nanoarrow::convert_array(x, double()),
    c(42, -7, 0, 1, 32767, NA, NA)
  )

  # A negative value is beyond the range of an unsigned type
  con <- local_arrow_con()
  write_values_table(con, c("'-1'", "'-0'", "'4294967295'"))
  x <- fetch_requested(con, nanoarrow::na_uint32(), c(
    "Column `x`: 2 values of type text converted to uint32",
    "Column `x`: 1 value of type text out of the range of uint32, NULL is returned"
  ))
  expect_identical(nanoarrow::convert_array(x, double()), c(NA, 0, 2^32 - 1))
})

test_that("bool takes 0 and 1, truncates reals, and is NULL beyond them", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c(
    "0", "1", "-1", "2", "0.5", "1.5", "-0.5", "2.0", "'1'", "'true'", "NULL"
  ))
  # 'true' has no leading integer: it reads as 0, as for CAST()
  x <- fetch_requested(con, nanoarrow::na_bool(), c(
    "Column `x`: 2 values of type text converted to bool",
    "Column `x`: 3 values of type real truncated to bool",
    "Column `x`: 3 values of type integer or real out of the range of bool, NULL is returned"
  ))
  expect_identical(
    nanoarrow::convert_array(x, logical()),
    c(FALSE, TRUE, NA, NA, FALSE, TRUE, FALSE, NA, TRUE, FALSE, NA)
  )
})

test_that("float takes the nearest float, NULL beyond its range", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # 2^24 + 1 is the smallest positive integer that a float doesn't hold;
  # 3.4028235e38 is beyond the largest float, but rounds to it
  write_values_table(con, c(
    "16777216", "16777217", "-16777217", "0.1", "3.4028235e38",
    "1e999", "-1e999", "'2.5'", "1e39", "-1e39", "'1e39'", "NULL"
  ))
  x <- fetch_requested(con, nanoarrow::na_float(), c(
    "Column `x`: 1 value of type text converted to float",
    "Column `x`: 2 values of type integer rounded to the nearest float",
    "Column `x`: 3 values of type real or text out of the range of float, NULL is returned"
  ))
  float_max <- (2 - 2^-23) * 2^127
  expect_identical(nanoarrow::convert_array(x, double()), c(
    2^24, 2^24, -2^24, as_float(0.1), float_max,
    Inf, -Inf, 2.5, NA, NA, NA, NA
  ))
})

test_that("double and int64 can be requested for the first chunk", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "2.5", "'3'", "9007199254740993"))

  # int64 truncates a real rather than widening to double
  x <- fetch_requested(con, nanoarrow::na_int64(), c(
    "Column `x`: 1 value of type text converted to int64",
    "Column `x`: 1 value of type real truncated to int64"
  ))
  expect_identical(arrow_hex64(x), c(
    "0000000000000001", "0000000000000002", "0000000000000003",
    "0020000000000001"
  ))

  x <- fetch_requested(con, nanoarrow::na_double(), c(
    "Column `x`: 1 value of type text converted to double",
    "Column `x`: 1 value of type integer rounded to the nearest double"
  ))
  expect_identical(nanoarrow::convert_array(x, double()), c(1, 2.5, 3, 2^53))
})

test_that("requested types hold also for NULL columns and empty results", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a TEXT, b, c REAL)")
  dbExecute(con, "INSERT INTO t VALUES (NULL, NULL, NULL), (NULL, NULL, NULL)")
  schema <- nanoarrow::na_struct(list(
    a = nanoarrow::na_int8(),
    b = nanoarrow::na_bool(),
    c = nanoarrow::na_uint64()
  ))
  formats <- c(a = "c", b = "b", c = "L")

  res <- local_arrow_result(con, "SELECT a, b, c FROM t")
  chunk <- expect_warnings(fetch_arrow_chunk(res, schema = schema))
  expect_valid_chunk(chunk)
  expect_equal(arrow_formats(chunk), formats)
  expect_equal(chunk$length, 2)
  expect_equal(
    vapply(chunk$children, function(child) child$null_count, numeric(1)),
    c(a = 2, b = 2, c = 2)
  )
  dbClearResult(res)

  res <- local_arrow_result(con, "SELECT a, b, c FROM t WHERE 0")
  chunk <- expect_warnings(fetch_arrow_chunk(res, schema = schema))
  expect_valid_chunk(chunk)
  expect_equal(arrow_formats(chunk), formats)
  expect_equal(chunk$length, 0)
})

test_that("requested types override the declared types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con(extended_types = TRUE)
  dbExecute(con, "CREATE TABLE t (s VARCHAR(10), d DATE)")
  dbExecute(con, "INSERT INTO t VALUES ('7', 19000)")
  res <- local_arrow_result(con, "SELECT s, d FROM t")
  schema <- nanoarrow::na_struct(list(
    s = nanoarrow::na_int32(),
    d = nanoarrow::na_int32()
  ))
  chunk <- expect_warnings(
    fetch_arrow_chunk(res, schema = schema),
    "Column `s`: 1 value of type text converted to int32"
  )
  expect_equal(arrow_formats(chunk), c(s = "i", d = "i"))
  expect_identical(
    nanoarrow::convert_array(chunk),
    data.frame(s = 7L, d = 19000L)
  )
})

test_that("the types that a first chunk decides can be requested", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(
    con,
    "SELECT 1 AS n, 2 AS s, 'a' AS b, '2024-01-02' AS d, '12:00:00' AS t,
       '2024-01-02 03:04:05' AS ts"
  )
  schema <- nanoarrow::na_struct(list(
    n = nanoarrow::na_na(),
    s = nanoarrow::na_string(),
    b = nanoarrow::na_binary(),
    d = nanoarrow::na_date32(),
    t = nanoarrow::na_time64("us"),
    ts = nanoarrow::na_timestamp("us", "UTC")
  ))
  chunk <- expect_warnings(fetch_arrow_chunk(res, schema = schema), c(
    "Column `n`: 1 value of type integer in a column of the null type, NULL is returned",
    "Column `s`: 1 value of type integer converted to utf8",
    "Column `b`: 1 value of type text converted to binary"
  ))
  expect_valid_chunk(chunk)
  expect_equal(
    arrow_formats(chunk),
    c(n = "n", s = "u", b = "z", d = "tdD", t = "ttu", ts = "tsu:UTC")
  )
  values <- arrow_values(chunk)
  expect_identical(values$s, "2")
  expect_identical(values$d, as.Date("2024-01-02"))
  expect_equal(as.numeric(values$t), 12 * 3600)
  expect_equal(values$ts, as.POSIXct("2024-01-02 03:04:05", tz = "UTC"))
})

test_that("an unsupported requested type fails before any row is read", {
  skip_if_not_installed("nanoarrow")
  types <- list(
    nanoarrow::na_half_float(),
    nanoarrow::na_large_string(),
    nanoarrow::na_large_binary(),
    nanoarrow::na_date64(),
    nanoarrow::na_time32("s"),
    nanoarrow::na_time64("ns"),
    nanoarrow::na_timestamp("us"),
    nanoarrow::na_timestamp("us", "Europe/Vienna"),
    nanoarrow::na_timestamp("ms", "UTC"),
    nanoarrow::na_dictionary(nanoarrow::na_string()),
    nanoarrow::na_list(nanoarrow::na_int8()),
    nanoarrow::na_struct(list(y = nanoarrow::na_int8())),
    nanoarrow::na_extension(nanoarrow::na_int8(), "some.extension")
  )
  con <- local_arrow_con()
  for (type in types) {
    res <- local_arrow_result(con, "SELECT 1 AS a, 2 AS b")
    schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int8(), b = type))
    expect_error(
      fetch_arrow_chunk(res, schema = schema),
      "^Can't build Arrow arrays of type .*, requested for column 2\\.$"
    )
    expect_error(
      read_arrow_stream(res, schema = schema),
      "^Can't build Arrow arrays of type .*, requested for column 2\\.$"
    )
    # The result isn't claimed for Arrow fetches, and has all its rows
    expect_identical(dbFetch(res), data.frame(a = 1L, b = 2L))
    dbClearResult(res)
  }
})

test_that("a requested schema must have one child for each column", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS a, 2 AS b")
  int8 <- nanoarrow::na_int8()

  expect_error(
    fetch_arrow_chunk(res, schema = nanoarrow::na_struct(list(a = int8))),
    "The requested Arrow schema has 1 column, the result has 2.",
    fixed = TRUE
  )
  expect_error(
    read_arrow_stream(
      res,
      schema = nanoarrow::na_struct(list(a = int8, b = int8, c = int8))
    ),
    "The requested Arrow schema has 3 columns, the result has 2.",
    fixed = TRUE
  )
  for (schema in list(int8, "int8", list(a = int8, b = int8))) {
    expect_error(
      fetch_arrow_chunk(res, schema = schema),
      "`schema` must be NULL or a struct nanoarrow_schema.",
      fixed = TRUE
    )
  }
  # The names of the children don't matter: the columns keep theirs
  chunk <- fetch_arrow_chunk(
    res,
    schema = nanoarrow::na_struct(list(x = int8, y = int8))
  )
  expect_equal(arrow_formats(chunk), c(a = "c", b = "c"))
})

test_that("requested types hold for the later chunks of the execution", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "300", "2.5", "4"))
  res <- local_arrow_result(con, "SELECT x FROM t WHERE id >= ? ORDER BY id")
  dbBind(res, list(1))
  int8 <- nanoarrow::na_struct(list(x = nanoarrow::na_int8()))
  int16 <- nanoarrow::na_struct(list(x = nanoarrow::na_int16()))

  first <- fetch_arrow_chunk(res, 1, schema = int8)
  expect_equal(arrow_formats(first), c(x = "c"))
  # The same request again, or none, keeps the types
  second <- expect_warnings(
    fetch_arrow_chunk(res, 1, schema = int8),
    "Column `x`: 1 value of type integer out of the range of int8, NULL is returned"
  )
  expect_equal(arrow_formats(second), c(x = "c"))
  third <- expect_warnings(
    fetch_arrow_chunk(res, 1),
    "Column `x`: 1 value of type real truncated to int8"
  )
  expect_equal(arrow_formats(third), c(x = "c"))

  # Other types fail, and leave the execution as it was
  expect_error(
    fetch_arrow_chunk(res, 1, schema = int16),
    "Can't request other Arrow types than those that the first chunk of this execution has fixed.",
    fixed = TRUE
  )
  expect_error(
    read_arrow_stream(res, schema = int16),
    "Can't request other Arrow types than those that the first chunk of this execution has fixed.",
    fixed = TRUE
  )
  rest <- fetch_arrow_chunk(res)
  expect_identical(nanoarrow::convert_array(rest)$x, 4L)
  expect_true(dbHasCompleted(res))

  # A new execution decides its types anew, unless requested again
  dbBind(res, list(2))
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1)), c(x = "l"))
  dbBind(res, list(2))
  expect_equal(arrow_formats(fetch_arrow_chunk(res, 1, schema = int16)), c(x = "s"))
})

test_that("a column of a requested non-text type takes text beyond the byte limit", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("'000000012'", "'000000034'", "'000000056'"))
  sql <- "SELECT x FROM t ORDER BY id"

  # A utf8 column of at most 10 bytes takes one value per chunk
  res <- local_limited_result(con, sql, 10)
  schema <- nanoarrow::na_struct(list(x = nanoarrow::na_string()))
  expect_equal(fetch_arrow_chunk(res, schema = schema)$length, 1)
  dbClearResult(res)

  # An int32 column takes them all
  res <- local_limited_result(con, sql, 5)
  schema <- nanoarrow::na_struct(list(x = nanoarrow::na_int32()))
  chunk <- expect_warnings(
    fetch_arrow_chunk(res, schema = schema),
    "Column `x`: 3 values of type text converted to int32"
  )
  expect_identical(nanoarrow::convert_array(chunk)$x, c(12L, 34L, 56L))
  expect_true(dbHasCompleted(res))
})

test_that("a chunk of requested types whose warning is made an error is kept", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "300", "3"))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  schema <- nanoarrow::na_struct(list(x = nanoarrow::na_uint8()))

  local({
    withr::local_options(warn = 2)
    expect_error(
      fetch_arrow_chunk(res, 2, schema = schema),
      "out of the range of uint8"
    )
  })
  expect_equal(dbGetRowCount(res), 0)

  # The kept chunk comes whole, without the warning, then the next one
  kept <- expect_warnings(fetch_arrow_chunk(res, 1, schema = schema))
  expect_equal(arrow_formats(kept), c(x = "C"))
  expect_equal(nanoarrow::convert_array(kept)$x, c(1, NA))
  rest <- fetch_arrow_chunk(res)
  expect_equal(arrow_formats(rest), c(x = "C"))
  expect_equal(nanoarrow::convert_array(rest)$x, 3)
})

test_that("a stream builds the requested types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "2", "1.5", "NULL"))
  res <- local_arrow_result(con, "SELECT x, x AS y FROM t ORDER BY id")
  schema <- nanoarrow::na_struct(list(
    x = nanoarrow::na_bool(),
    y = nanoarrow::na_float()
  ))

  stream <- read_arrow_stream(res, 2, schema = schema)
  expect_equal(schema_formats(stream$get_schema()), c(x = "b", y = "f"))
  first <- expect_warnings(
    stream$get_next(),
    "Column `x`: 1 value of type integer out of the range of bool, NULL is returned"
  )
  expect_equal(arrow_formats(first), c(x = "b", y = "f"))
  second <- expect_warnings(stream$get_next(), c(
    "Column `x`: 1 value of type real truncated to bool"
  ))
  expect_null(stream$get_next())
  expect_identical(
    rbind(nanoarrow::convert_array(first), nanoarrow::convert_array(second)),
    data.frame(x = c(TRUE, NA, TRUE, NA), y = c(1, 2, 1.5, NA))
  )
})

test_that("a stream with requested types fails at once on a wrong schema", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT 1 AS a")
  expect_error(
    read_arrow_stream(res, schema = nanoarrow::na_struct(list())),
    "The requested Arrow schema has 0 columns, the result has 1.",
    fixed = TRUE
  )
  # The result isn't claimed for Arrow fetches
  expect_identical(dbFetch(res), data.frame(a = 1L))
})

test_that("a failed first fetch leaves the requested types open", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "2"))
  # The second row fails with an SQLite error
  res <- local_arrow_result(
    con,
    "SELECT CASE WHEN x = 2 THEN abs(-9223372036854775808) ELSE x END AS x
     FROM t WHERE id >= ? ORDER BY id"
  )
  dbBind(res, list(1))
  int8 <- nanoarrow::na_struct(list(x = nanoarrow::na_int8()))
  int16 <- nanoarrow::na_struct(list(x = nanoarrow::na_int16()))
  expect_error(fetch_arrow_chunk(res, schema = int8), "integer overflow")

  # The failure comes again, also for other types or a wrong schema,
  # rather than an error about the types
  expect_error(fetch_arrow_chunk(res, schema = int16), "integer overflow")
  expect_error(
    fetch_arrow_chunk(res, schema = nanoarrow::na_struct(list())),
    "integer overflow"
  )

  # A new execution takes other requested types
  dbBind(res, list(1))
  expect_equal(
    arrow_formats(fetch_arrow_chunk(res, 1, schema = int16)),
    c(x = "s")
  )
})

test_that("only the requested types count, not nullability or metadata", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "NULL"))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  child <- nanoarrow::na_int8(nullable = FALSE)
  child$metadata <- list(key = "value")
  schema <- nanoarrow::na_struct(list(y = child))

  chunk <- fetch_arrow_chunk(res, schema = schema)
  out <- nanoarrow::infer_nanoarrow_schema(chunk)$children$x
  expect_equal(out$format, "c")
  # Always nullable, without the metadata
  expect_equal(out$flags, 2L)
  expect_length(out$metadata, 0)
  expect_identical(nanoarrow::convert_array(chunk)$x, c(1L, NA))
})

test_that("a stream read on another thread builds the requested types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "300", "2.5", "NULL"))
  res <- local_arrow_result(con, "SELECT x, x AS y FROM t ORDER BY id")
  schema <- nanoarrow::na_struct(list(
    x = nanoarrow::na_uint8(),
    y = nanoarrow::na_float()
  ))
  stream <- read_arrow_stream(res, 2, schema = schema)

  # The warnings come on R's main thread, at its next call on the result
  out <- expect_warnings(stream_on_thread(stream, "read"))
  expect_identical(out$code, 0L)
  expect_identical(schema_formats(out$schema), c(x = "C", y = "f"))
  expect_identical(
    vapply(out$chunks, function(chunk) arrow_formats(chunk)[["x"]], ""),
    c("C", "C")
  )
  values <- do.call(rbind, lapply(out$chunks, nanoarrow::convert_array))
  expect_equal(values$x, c(1, NA, 2, NA))
  expect_identical(values$y, c(1, 300, 2.5, NA))
  expect_warnings(dbHasCompleted(res), c(
    "Column `x`: 1 value of type integer out of the range of uint8, NULL is returned",
    "Column `x`: 1 value of type real truncated to uint8"
  ))
  stream$release()
})
