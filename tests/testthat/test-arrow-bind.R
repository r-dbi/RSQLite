# The internal bind_arrow_stream(): binds the rows of an Arrow array stream
# as dbBind() binds the rows of a data frame,
# see SqliteArrowParamSource in src/SqliteParamSource.h.

test_that("integers of every width and booleans bind as integers", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  widths <- list(
    list(nanoarrow::na_int8(), 1, c(-128, 127)),
    list(nanoarrow::na_uint8(), 1, c(0, 255)),
    list(nanoarrow::na_int16(), 2, c(-32768, 32767)),
    list(nanoarrow::na_uint16(), 2, c(0, 65535)),
    # R reads the smallest int32 as NA
    list(nanoarrow::na_int32(), 4, c(-2^31 + 1, 2^31 - 1)),
    list(nanoarrow::na_uint32(), 4, c(0, 2^32 - 1)),
    # Beyond double precision, and the largest uint64 that a double holds
    # below the range of int64
    list(nanoarrow::na_int64(), 8, c(-2^62, 2^62)),
    list(nanoarrow::na_uint64(), 8, c(0, 2^63 - 2^10))
  )
  for (width in widths) {
    values <- c(width[[3]][1], NA, width[[3]][2])
    column <- arrow_int_array(values, width[[1]], width[[2]])
    out <- bind_arrow_values(con, column)
    expect_identical(
      as.character(out$x),
      c(sprintf("%.0f", values[1]), NA, sprintf("%.0f", values[3])),
      info = width[[1]]$format
    )
    expect_identical(out$t, c("integer", "null", "integer"))
  }

  out <- bind_arrow_values(con, nanoarrow::as_nanoarrow_array(c(TRUE, NA, FALSE)))
  expect_identical(out$x, c(1L, NA, 0L))
  expect_identical(out$t, c("integer", "null", "integer"))
})

test_that("floats and doubles bind as reals", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  for (schema in list(nanoarrow::na_float(), nanoarrow::na_double())) {
    column <- nanoarrow::as_nanoarrow_array(c(1.5, NA, -2), schema = schema)
    out <- bind_arrow_values(con, column)
    expect_identical(out$x, c(1.5, NA, -2))
    expect_identical(out$t, c("real", "null", "real"))
  }
})

test_that("text and blobs bind as text and blobs, also when empty", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  for (schema in list(nanoarrow::na_string(), nanoarrow::na_large_string())) {
    column <- nanoarrow::as_nanoarrow_array(c("ä", NA, ""), schema = schema)
    out <- bind_arrow_values(con, column)
    expect_identical(out$x, c("ä", NA, ""))
    expect_identical(out$t, c("text", "null", "text"))
  }

  blobs <- blob::blob(as.raw(1:2), NULL, raw())
  for (schema in list(nanoarrow::na_binary(), nanoarrow::na_large_binary())) {
    column <- nanoarrow::as_nanoarrow_array(blobs, schema = schema)
    out <- bind_arrow_values(con, column)
    expect_identical(out$x, blobs)
    expect_identical(out$t, c("blob", "null", "blob"))
  }
})

test_that("the null type and a null row of the struct array bind NULL", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  out <- bind_arrow_values(con, arrow_null_array(2))
  expect_identical(out$t, c("null", "null"))

  dbExecute(con, "CREATE TABLE t (a, b)")
  params <- arrow_struct(
    a = nanoarrow::as_nanoarrow_array(1:3),
    b = nanoarrow::as_nanoarrow_array(c("x", "y", "z"))
  )
  params <- nanoarrow::nanoarrow_array_modify(
    params,
    list(null_count = 1, buffers = list(arrow_validity(c(TRUE, FALSE, TRUE))))
  )
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a, $b)")
  bind_arrow_stream(res, params)
  expect_equal(dbGetRowsAffected(res), 3)
  dbClearResult(res)
  expect_identical(
    dbGetQuery(con, "SELECT a, b FROM t"),
    data.frame(a = c(1L, NA, 3L), b = c("x", NA, "z"))
  )
})

test_that("named placeholders take columns by name, others by position", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  params <- data.frame(b = c("x", "y"), a = 1:2)
  expected <- data.frame(a = 1:2, b = c("x", "y"))
  for (sql in c("SELECT $a AS a, $b AS b", "SELECT :a AS a, @b AS b")) {
    res <- dbSendQuery(con, sql)
    bind_arrow_stream(res, params)
    expect_identical(dbFetch(res), expected)
    dbClearResult(res)
  }

  # Columns without names, as dbBind() takes the elements of an unnamed list
  params <- data.frame(1:2, c("x", "y"), fix.empty.names = FALSE)
  for (sql in c("SELECT ? AS a, ? AS b", "SELECT ?1 AS a, ?2 AS b")) {
    res <- dbSendQuery(con, sql)
    bind_arrow_stream(res, params)
    expect_identical(dbFetch(res), expected)
    dbClearResult(res)
  }
})

test_that("parameters that don't match fail as with dbBind(), and keep the previous bind", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  cases <- list(
    list("SELECT ? AS a", data.frame(1:2, 3:4, fix.empty.names = FALSE)),
    list("SELECT ? AS a, ? AS b", data.frame(1:2, fix.empty.names = FALSE)),
    list("SELECT ? AS a", data.frame(a = 1:2)),
    list("SELECT $a AS a, $b AS b", data.frame(a = 1:2)),
    list("SELECT $a AS a", data.frame(a = 1:2, b = 3:4)),
    list("SELECT ? AS a, $b AS b", data.frame(1:2, b = 3:4)),
    list("SELECT 1 AS a", data.frame(a = 1:2))
  )
  for (case in cases) {
    res <- dbSendQuery(con, case[[1]])
    expected <- tryCatch(dbBind(res, case[[2]]), error = conditionMessage)
    expect_type(expected, "character")
    expect_error(bind_arrow_stream(res, case[[2]]), expected, fixed = TRUE)
    dbClearResult(res)
  }

  # The previous bind goes on, and a stream refused for its type stays readable
  res <- dbSendQuery(con, "SELECT $a AS a")
  bind_arrow_stream(res, data.frame(a = 1:3))
  expect_identical(dbFetch(res, n = 1), data.frame(a = 1L))

  stream <- nanoarrow::as_nanoarrow_array_stream(data.frame(a = Sys.Date()))
  expect_error(
    bind_arrow_stream(res, stream),
    "Can't bind parameter 1 ($a) of Arrow type date32.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_error(
    bind_arrow_stream(res, data.frame(b = 1:3)),
    "No value given for placeholder a",
    fixed = TRUE
  )
  expect_error(
    bind_arrow_stream(
      res,
      nanoarrow::basic_array_stream(list(nanoarrow::as_nanoarrow_array(1:3)))
    ),
    "Parameters must be an Arrow stream of struct arrays",
    fixed = TRUE
  )
  expect_identical(dbFetch(res), data.frame(a = 2:3))
  expect_identical(nanoarrow::convert_array_stream(stream)$a, Sys.Date())
  dbClearResult(res)
})

test_that("a row that fails to bind leaves the result unbound after the rows before it", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a INTEGER UNIQUE)")
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)")

  # A uint64 beyond int64 in the second row
  params <- arrow_struct(
    a = arrow_int_array(c(1, 2^63, 3), nanoarrow::na_uint64(), 8)
  )
  expect_error(
    bind_arrow_stream(res, params),
    paste(
      "Can't bind parameter 1 ($a) in row 2:",
      "the value 9223372036854775808 is beyond the range of a signed 64-bit integer."
    ),
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 1)
  expect_error(dbFetch(res), "Query needs to be bound before fetching")

  # A constraint in the second array; the next bind works
  stream <- nanoarrow::basic_array_stream(list(
    nanoarrow::as_nanoarrow_array(data.frame(a = 2:3)),
    nanoarrow::as_nanoarrow_array(data.frame(a = c(4L, 1L, 5L)))
  ))
  expect_error(bind_arrow_stream(res, stream), class = "RSQLite_error_constraint")
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 3)

  bind_arrow_stream(res, data.frame(a = 6L))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 1)
  dbClearResult(res)
  expect_identical(dbGetQuery(con, "SELECT a FROM t")$a, c(1:4, 6L))
})

test_that("a stream that fails in the middle fails the bind after the rows before it", {
  skip_if_not_installed("nanoarrow")
  # A stream of RSQLite on another connection, read as the rows are bound,
  # whose fifth row fails
  source_con <- local_json_error_at_5()
  source <- local_arrow_result(source_con, "SELECT length(json(v)) AS a FROM t1")
  stream <- read_arrow_stream(source, 2)

  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a)")
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)")
  expect_error(
    bind_arrow_stream(res, stream),
    "Can't read the Arrow parameters: malformed JSON",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  # The chunk of rows 3 and 4 comes before the failure
  expect_false(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 4)
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 4)
})

test_that("an empty stream runs no row", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a)")
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int32()))

  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)")
  bind_arrow_stream(res, nanoarrow::basic_array_stream(list(), schema = schema))
  expect_true(dbHasCompleted(res))
  expect_equal(dbGetRowsAffected(res), 0)
  dbClearResult(res)

  res <- dbSendQuery(con, "SELECT $a AS a")
  bind_arrow_stream(res, nanoarrow::basic_array_stream(list(), schema = schema))
  expect_identical(dbFetch(res), data.frame(a = logical()))
  dbClearResult(res)
})

test_that("the arrays of a stream are read as the rows are fetched", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  arrays <- list(
    nanoarrow::as_nanoarrow_array(data.frame(a = 1:2)),
    nanoarrow::as_nanoarrow_array(data.frame(a = integer())),
    nanoarrow::as_nanoarrow_array(data.frame(a = 3:5))
  )
  res <- local_arrow_result(con, "SELECT $a * 10 AS a")
  bind_arrow_stream(res, nanoarrow::basic_array_stream(arrays))
  expect_identical(dbFetch(res, n = 3), data.frame(a = c(10L, 20L, 30L)))
  expect_false(dbHasCompleted(res))
  expect_identical(dbFetch(res), data.frame(a = c(40L, 50L)))
  expect_true(dbHasCompleted(res))
})

test_that("a stream is read to the end first while a statement of the connection reads", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:3))

  # Read lazily, the stream of a second result would see the rows the INSERT
  # writes: without the LIMIT, the bind would never end
  sql <- "SELECT a FROM t LIMIT 100"
  other <- local_second_result(con, sql)
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)")
  bind_arrow_stream(res, read_arrow_stream(other, 1))
  expect_equal(dbGetRowsAffected(res), 3)
  expect_equal(dbGetRowCount(other), 3)
  dbClearResult(res)
  dbClearResult(other)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 6)

  # Also when another producer wraps the stream
  other <- local_second_result(con, sql)
  stream <- nanoarrow::array_stream_set_finalizer(
    read_arrow_stream(other, 1),
    function() NULL
  )
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)")
  bind_arrow_stream(res, stream)
  expect_equal(dbGetRowsAffected(res), 6)
  dbClearResult(res)
  dbClearResult(other)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 12)

  # A stream of the result itself binds the rows of its current execution,
  # also with all of them in the chunk that the schema has read,
  # and also wrapped
  for (n in c(1, 3, 10)) for (wrap in c(FALSE, TRUE)) {
    res <- dbSendQuery(con, "SELECT $a * 10 AS a")
    dbBind(res, data.frame(a = 1:3))
    stream <- read_arrow_stream(res, n)
    if (wrap) {
      stream <- nanoarrow::array_stream_set_finalizer(stream, function() NULL)
    }
    bind_arrow_stream(res, stream)
    expect_identical(
      nanoarrow::convert_array_stream(read_arrow_stream(res))$a,
      c(100, 200, 300)
    )
    dbClearResult(res)
  }

  # A stream whose result was cleared fails before the bind
  source <- dbSendQuery(con, "SELECT a FROM t")
  stream <- read_arrow_stream(source, 1)
  expect_warning(
    res <- dbSendStatement(con, "INSERT INTO t VALUES ($a)"),
    "Closing open result set"
  )
  expect_error(bind_arrow_stream(res, stream), "has been cleared")
  expect_false(dbHasCompleted(res))
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 12)
})

test_that("checks that need only the schema come before a stream is read to the end", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con(extended_types = TRUE)
  dbWriteTable(con, "t", data.frame(a = 1:3, d = Sys.Date() + 0:2))

  # A type that can't be bound
  other <- local_second_result(con, "SELECT d FROM t")
  stream <- read_arrow_stream(other, 1)
  res <- dbSendStatement(con, "INSERT INTO t (d) VALUES ($d)")
  expect_error(
    bind_arrow_stream(res, stream),
    "Can't bind parameter 1 ($d) of Arrow type date32.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_equal(dbGetRowCount(other), 0)
  expect_identical(
    nanoarrow::convert_array_stream(stream)$d,
    Sys.Date() + 0:2
  )
  dbClearResult(res)
  dbClearResult(other)

  # The number of parameters
  other <- local_second_result(con, "SELECT a AS '', a AS '' FROM t")
  stream <- read_arrow_stream(other, 1)
  res <- dbSendStatement(con, "INSERT INTO t (a) VALUES (?)")
  expect_error(
    bind_arrow_stream(res, stream),
    "Query requires 1 params; 2 supplied.",
    fixed = TRUE
  )
  expect_equal(nrow(nanoarrow::convert_array_stream(stream)), 3)
  dbClearResult(res)
  dbClearResult(other)

  # A stream of the result itself keeps the previous bind
  res <- dbSendQuery(con, "SELECT ?1 * 10 AS '', ?1 AS ''")
  dbBind(res, list(1:3))
  expect_error(
    bind_arrow_stream(res, read_arrow_stream(res, 1)),
    "Query requires 1 params; 2 supplied.",
    fixed = TRUE
  )
  expect_equal(nrow(nanoarrow::convert_array_stream(read_arrow_stream(res))), 3)
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 3)
})

test_that("text that isn't valid UTF-8 or holds a NUL byte, and bad offsets, fail at their row", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT $x AS x")

  params <- arrow_struct(x = arrow_utf8_bytes(as.raw(c(0x61, 0x00, 0x62))))
  expect_error(
    bind_arrow_stream(res, params),
    "Can't bind parameter 1 ($x) in row 1: the text contains a NUL byte.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  params <- arrow_struct(x = arrow_utf8_bytes(as.raw(c(0xff, 0xfe))))
  expect_error(
    bind_arrow_stream(res, params),
    "Can't bind parameter 1 ($x) in row 1: the text isn't valid UTF-8.",
    fixed = TRUE,
    class = "RSQLite_error"
  )

  # A middle offset beyond the data, which the default validation misses
  bad <- nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(nanoarrow::na_string()),
    list(
      length = 2,
      null_count = 0,
      buffers = list(NULL, c(0L, 200L, 2L), as.raw(c(0x61, 0x62)))
    ),
    validate = FALSE
  )
  params <- nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(
      nanoarrow::na_struct(list(x = nanoarrow::na_string()))
    ),
    list(length = 2, children = list(x = bad)),
    validate = FALSE
  )
  expect_error(
    bind_arrow_stream(
      res,
      nanoarrow::basic_array_stream(list(params), validate = FALSE)
    ),
    "Invalid Arrow parameters",
    class = "RSQLite_error"
  )
  expect_error(dbFetch(res), "Query needs to be bound before fetching")
})

test_that("a stream of RSQLite on another connection is read as the rows are bound", {
  skip_if_not_installed("nanoarrow")
  source_con <- local_arrow_con()
  dbWriteTable(source_con, "t", data.frame(a = 1:3))
  source <- local_arrow_result(source_con, "SELECT a FROM t")

  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT $a AS a")
  bind_arrow_stream(res, read_arrow_stream(source, 1))
  expect_equal(dbGetRowCount(source), 1)
  expect_identical(dbFetch(res), data.frame(a = 1:3))
  expect_equal(dbGetRowCount(source), 3)
  dbClearResult(source)

  # Also after a bind of the result whose rows weren't all read
  source <- local_arrow_result(source_con, "SELECT a FROM t")
  dbBind(res, data.frame(a = 1:2))
  expect_identical(dbFetch(res, n = 1), data.frame(a = 1L))
  bind_arrow_stream(res, read_arrow_stream(source, 1))
  expect_equal(dbGetRowCount(source), 1)
  expect_identical(dbFetch(res), data.frame(a = 1:3))
  dbClearResult(source)

  # Also with a stream of the result from an earlier execution still alive,
  # which reads no more
  arrow_res <- local_second_result(con, "SELECT $a AS a")
  dbBind(arrow_res, data.frame(a = 1:2))
  stale <- read_arrow_stream(arrow_res, 1)
  dbBind(arrow_res, data.frame(a = 5:6))
  source <- local_arrow_result(source_con, "SELECT a FROM t")
  bind_arrow_stream(arrow_res, read_arrow_stream(source, 1))
  expect_equal(dbGetRowCount(source), 1)
  expect_equal(
    nanoarrow::convert_array_stream(read_arrow_stream(arrow_res))$a,
    1:3
  )
  expect_error(stale$get_next(), "bound to new parameters")
  dbClearResult(source)

  # Another result of the connection that is reading makes the bind read
  # the stream to its end first, also if the stream doesn't read it
  source <- local_arrow_result(source_con, "SELECT a FROM t")
  other <- local_second_result(con, "SELECT 1 UNION ALL SELECT 2")
  expect_identical(nrow(dbFetch(other, n = 1)), 1L)
  bind_arrow_stream(res, read_arrow_stream(source, 1))
  expect_equal(dbGetRowCount(source), 3)
  expect_identical(dbFetch(res), data.frame(a = 1:3))
})

test_that("a stream that fails while it is read to the end keeps the previous bind", {
  skip_if_not_installed("nanoarrow")
  con <- local_json_error_at_5()
  res <- local_arrow_result(con, "SELECT $a AS a")
  dbBind(res, data.frame(a = 1:2))

  # The stream of a second result on the connection is read first,
  # and fails with its third chunk
  other <- local_second_result(con, "SELECT length(json(v)) AS a FROM t1")
  stream <- read_arrow_stream(other, 2)
  expect_error(bind_arrow_stream(res, stream), "malformed JSON")
  expect_equal(dbGetRowCount(other), 4)
  expect_error(stream$get_next(), "malformed JSON")
  expect_identical(dbFetch(res), data.frame(a = 1:2))
})
