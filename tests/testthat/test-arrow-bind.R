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

test_that("half floats bind as reals, also subnormals, infinities and NaN", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  column <- nanoarrow::as_nanoarrow_array(
    c(1.5, NA, -65504),
    schema = nanoarrow::na_half_float()
  )
  out <- expect_bound_as_dbBind(con, column)
  expect_identical(out$x, c(1.5, NA, -65504))
  expect_identical(out$t, c("real", "null", "real"))

  # By their bits: the smallest and the largest subnormal,
  # the smallest normal number, zero, negative zero, infinities and NaN.
  # nanoarrow converts subnormals to R as the wrong numbers.
  bits <- c(0x0001, 0x03ff, 0x0400, 0x0000, 0x8000, 0x7c00, 0xfc00, 0x7e00)
  out <- bind_arrow_values(
    con,
    arrow_int_array(bits, nanoarrow::na_half_float(), 2)
  )
  expected <- c(2^-24, 1023 * 2^-24, 2^-14, 0, -0, Inf, -Inf, NA)
  expect_identical(out$x, expected)
  expect_identical(1 / out$x[4:5], c(Inf, -Inf))
  expect_identical(out$t, c(rep("real", 7), "null"))

  # A NaN binds NULL, as with dbBind()
  res <- local_arrow_result(con, "SELECT $x AS x, typeof($x) AS t")
  dbBind(res, list(x = c(expected[1:7], NaN)))
  expect_identical(dbFetch(res), out)
})

test_that("dates, times, timestamps and durations of every unit bind as dbBind() binds their conversion", {
  skip_if_not_installed("nanoarrow")
  # The type, the size of its values in bytes, two values in its unit,
  # and the factor that converts them to the numbers of Date (days),
  # POSIXct (seconds since the epoch), hms (seconds since midnight)
  # and difftime (seconds) that nanoarrow converts them to.
  # 9 ms, 5 us and 3 ns are values whose seconds differ in the last bit
  # between a multiplication by the factor, as nanoarrow converts them,
  # and a division by the units per second.
  cases <- list(
    list(nanoarrow::na_date32(), 4, c(18263, -1), 1),
    list(nanoarrow::na_date64(), 8, c(1577923200009, -86400000), 1e-3),
    list(nanoarrow::na_time32("s"), 4, c(45296, 0), 1),
    list(nanoarrow::na_time32("ms"), 4, c(45296009, 9), 1e-3),
    list(nanoarrow::na_time64("us"), 8, c(45296000005, 5), 1e-6),
    list(nanoarrow::na_time64("ns"), 8, c(45296000000003, 3), 1e-9)
  )
  units <- c(s = 1, ms = 1e-3, us = 1e-6, ns = 1e-9)
  values <- c(s = 1577923200, ms = 9, us = 5, ns = 3)
  for (unit in names(units)) {
    for (tz in c("", "UTC", "Europe/Zurich")) {
      cases[[length(cases) + 1]] <- list(
        nanoarrow::na_timestamp(unit, timezone = tz),
        8,
        c(values[[unit]], -3),
        units[[unit]]
      )
    }
    cases[[length(cases) + 1]] <- list(
      nanoarrow::na_duration(unit),
      8,
      c(5400 / units[[unit]], -9),
      units[[unit]]
    )
  }

  for (extended_types in c(FALSE, TRUE)) {
    con <- local_arrow_con(extended_types = extended_types)
    for (case in cases) {
      info <- paste(case[[1]]$format, extended_types)
      column <- arrow_int_array(c(case[[3]][1], NA, case[[3]][2]), case[[1]], case[[2]])
      # The type of the column that dbWriteTable() would create
      type <- dbDataType(con, nanoarrow::convert_array(column))
      for (declared in c("", type)) {
        out <- expect_bound_as_dbBind(con, column, declared)
        expect_identical(out$t[2], "null", info = info)
      }
      if (!extended_types) {
        # Untyped, read back as stored
        out <- expect_bound_as_dbBind(con, column)
        expect_identical(out$x, c(case[[3]][1], NA, case[[3]][2]) * case[[4]], info = info)
        expect_identical(out$t, c("real", "null", "real"), info = info)
      }
    }
  }
})

test_that("a duration binds as seconds, as dbBind() binds a difftime in seconds", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  minutes <- as.difftime(c(90, NA), units = "mins")
  column <- nanoarrow::as_nanoarrow_array(
    minutes,
    schema = nanoarrow::na_duration("ms")
  )
  expect_identical(bind_arrow_values(con, column)$x, c(5400, NA))
  # dbBind() binds the bare number of a difftime in other units
  res <- local_arrow_result(con, "SELECT $x AS x")
  dbBind(res, list(x = minutes))
  expect_identical(dbFetch(res)$x, c(90, NA))
  dbBind(res, list(x = nanoarrow::convert_array(column)))
  expect_identical(dbFetch(res)$x, c(5400, NA))
})

test_that("dates, times and timestamps of the read path bind back as they were stored", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("hms")
  con <- local_arrow_con(extended_types = TRUE)
  columns <- "(a INTEGER, b REAL, c TEXT, d BLOB, e DATE, f TIME, g TIMESTAMP)"
  dbExecute(con, paste("CREATE TABLE t", columns))
  df <- data.frame(
    a = c(1L, NA, 3L),
    b = c(1.5, 2, NA),
    c = c("x", NA, ""),
    d = blob::blob(as.raw(1:2), NULL, raw()),
    e = as.Date(c("2020-01-01", NA, "1960-05-06")),
    f = hms::hms(c(1.5, NA, 3600)),
    g = .POSIXct(c(0.5, NA, 1e9), tz = "UTC")
  )
  res <- dbSendStatement(con, "INSERT INTO t VALUES (:a, :b, :c, :d, :e, :f, :g)")
  bind_arrow_stream(res, df)
  expect_equal(dbGetRowsAffected(res), 3)
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT * FROM t"), df, ignore_attr = "class")

  # The int64, double, utf8, binary, date32, time64 and timestamp columns
  # of a chunk of the read path
  chunk <- fetch_arrow_all(con, "SELECT * FROM t")
  expect_identical(
    unname(arrow_formats(chunk)),
    c("l", "g", "u", "z", "tdD", "ttu", "tsu:UTC")
  )
  dbExecute(con, paste("CREATE TABLE t2", columns))
  res <- dbSendStatement(con, "INSERT INTO t2 VALUES (:a, :b, :c, :d, :e, :f, :g)")
  bind_arrow_stream(res, chunk)
  dbClearResult(res)
  sql <- "SELECT %s FROM %s"
  all_typeof <- paste0("typeof(", letters[1:7], ")", collapse = ", ")
  for (what in c("*", all_typeof)) {
    expect_identical(
      dbGetQuery(con, sprintf(sql, what, "t2")),
      dbGetQuery(con, sprintf(sql, what, "t"))
    )
  }
})

test_that("a dictionary binds the values its indices point to", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()

  # A factor, with an unused level
  column <- nanoarrow::as_nanoarrow_array(
    factor(c("b", NA, "a", "b"), levels = c("a", "b", "c"))
  )
  out <- expect_bound_as_dbBind(con, column)
  expect_identical(out$x, c("b", NA, "a", "b"))
  expect_identical(out$t, c("text", "null", "text", "text"))

  # Indices of every integer type, with a null index and a null value
  values <- arrow_int_array(c(18263, 0, NA), nanoarrow::na_date32(), 4)
  indexes <- list(
    list(nanoarrow::na_int8(), 1),
    list(nanoarrow::na_uint8(), 1),
    list(nanoarrow::na_int16(), 2),
    list(nanoarrow::na_uint16(), 2),
    list(nanoarrow::na_int32(), 4),
    list(nanoarrow::na_uint32(), 4),
    list(nanoarrow::na_int64(), 8),
    list(nanoarrow::na_uint64(), 8)
  )
  for (index in indexes) {
    schema <- nanoarrow::na_dictionary(nanoarrow::na_date32(), index[[1]])
    column <- nanoarrow::nanoarrow_array_modify(
      arrow_int_array(c(1, NA, 0, 2), schema, index[[2]]),
      list(dictionary = values)
    )
    out <- expect_bound_as_dbBind(con, column)
    expect_identical(out$x, c(0, NA, 18263, NA), info = index[[1]]$format)
    expect_identical(out$t, c("real", "null", "real", "null"))
  }

  # A sliced dictionary array over a sliced dictionary
  column <- nanoarrow::nanoarrow_array_modify(
    arrow_int_array(
      c(0, 1, 0, 2),
      nanoarrow::na_dictionary(nanoarrow::na_string()),
      4
    ),
    list(
      offset = 1,
      length = 3,
      dictionary = nanoarrow::nanoarrow_array_modify(
        nanoarrow::as_nanoarrow_array(c("a", "b", "c", "d")),
        list(offset = 1, length = 3)
      )
    )
  )
  out <- expect_bound_as_dbBind(con, column)
  expect_identical(out$x, c("c", "b", "d"))

  # A dictionary of a scaled type
  column <- nanoarrow::nanoarrow_array_modify(
    arrow_int_array(
      c(1, 0, NA),
      nanoarrow::na_dictionary(nanoarrow::na_timestamp("ms", "UTC"), nanoarrow::na_int8()),
      1
    ),
    list(dictionary = arrow_int_array(c(9, -1500), nanoarrow::na_timestamp("ms", "UTC"), 8))
  )
  out <- expect_bound_as_dbBind(con, column)
  expect_identical(out$x, c(-1500, 9, NA) * 1e-3)

  # A dictionary that changes from one array of the stream to the next
  arrays <- lapply(list(c("a", "b"), c("z", "y", "x")), function(levels) {
    nanoarrow::as_nanoarrow_array(
      data.frame(x = factor(rev(levels), levels = levels))
    )
  })
  res <- local_arrow_result(con, "SELECT $x AS x")
  bind_arrow_stream(res, nanoarrow::basic_array_stream(arrays))
  expect_identical(dbFetch(res), data.frame(x = c("b", "a", "x", "y", "z")))
})

test_that("a dictionary index out of range or of values that can't be bound fails", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT $x AS x")

  column <- nanoarrow::nanoarrow_array_modify(
    arrow_int_array(c(0, 2), nanoarrow::na_dictionary(nanoarrow::na_string()), 4),
    list(dictionary = nanoarrow::as_nanoarrow_array(c("a", "b"))),
    validate = FALSE
  )
  params <- nanoarrow::nanoarrow_array_modify(
    nanoarrow::nanoarrow_array_init(
      nanoarrow::na_struct(list(x = nanoarrow::infer_nanoarrow_schema(column)))
    ),
    list(length = 2, children = list(x = column)),
    validate = FALSE
  )
  expect_error(
    bind_arrow_stream(res, nanoarrow::basic_array_stream(list(params), validate = FALSE)),
    "Can't bind parameter 1 ($x) in row 2: the dictionary index 2 is out of range for 2 values.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_error(dbFetch(res), "Query needs to be bound before fetching")

  # A negative index, and a uint64 index beyond the range of int64,
  # in a later array of the stream
  indexes <- list(
    list(nanoarrow::na_int8(), 1, -1, "-1"),
    list(nanoarrow::na_uint64(), 8, 2^63, "9223372036854775808")
  )
  for (index in indexes) {
    schema <- nanoarrow::na_dictionary(nanoarrow::na_string(), index[[1]])
    arrays <- lapply(list(c(0, 1), c(1, index[[3]])), function(values) {
      column <- nanoarrow::nanoarrow_array_modify(
        arrow_int_array(values, schema, index[[2]]),
        list(dictionary = nanoarrow::as_nanoarrow_array(c("a", "b"))),
        validate = FALSE
      )
      nanoarrow::nanoarrow_array_modify(
        nanoarrow::nanoarrow_array_init(nanoarrow::na_struct(list(x = schema))),
        list(length = 2, children = list(x = column)),
        validate = FALSE
      )
    })
    bind_arrow_stream(res, nanoarrow::basic_array_stream(arrays, validate = FALSE))
    expect_identical(dbFetch(res, n = 2), data.frame(x = c("a", "b")))
    expect_error(
      dbFetch(res),
      paste0(
        "Can't bind parameter 1 ($x) in row 4: the dictionary index ",
        index[[4]],
        " is out of range for 2 values."
      ),
      fixed = TRUE,
      class = "RSQLite_error"
    )
  }

  struct <- nanoarrow::na_struct(list(y = nanoarrow::na_int32()))
  column <- nanoarrow::nanoarrow_array_init(nanoarrow::na_dictionary(struct))
  expect_error(
    bind_arrow_stream(res, arrow_struct(x = column)),
    "Can't bind parameter 1 ($x) of Arrow type dictionary(int32)<struct<y: int32>>.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
})

test_that("sliced struct arrays and sliced columns bind their own rows", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  values <- function(array) {
    res <- dbSendQuery(con, "SELECT :x AS x, :y AS y, :z AS z, :b AS b, :d AS d")
    on.exit(dbClearResult(res))
    bind_arrow_stream(res, nanoarrow::basic_array_stream(list(array)))
    dbFetch(res)
  }
  array <- nanoarrow::as_nanoarrow_array(data.frame(
    x = c(10L, 20L, 30L, 40L, 50L),
    y = c("a", NA, "ccc", "", "e"),
    # Booleans and validity bitmaps start at a bit offset
    z = c(TRUE, FALSE, FALSE, TRUE, NA),
    b = blob::blob(as.raw(1), NULL, raw(), as.raw(4), as.raw(5)),
    d = as.Date("2020-01-01") + 0:4
  ))
  expected <- function(x, y, z, b, d) {
    data.frame(x = x, y = y, z = z, b = blob::as_blob(b), d = d + 18262)
  }

  # The offset of the struct array applies to its columns,
  # also with a validity bitmap of its own
  sliced <- nanoarrow::nanoarrow_array_modify(array, list(offset = 1, length = 3))
  expect_identical(
    values(sliced),
    expected(c(20L, 30L, 40L), c(NA, "ccc", ""), c(0L, 0L, 1L), list(NULL, raw(), as.raw(4)), 1:3)
  )
  validity <- arrow_validity(c(TRUE, TRUE, FALSE, TRUE, TRUE))
  sliced <- nanoarrow::nanoarrow_array_modify(
    array,
    list(offset = 1, length = 3, null_count = 1, buffers = list(validity))
  )
  expect_identical(
    values(sliced),
    expected(c(20L, NA, 40L), c(NA, NA, ""), c(0L, NA, 1L), list(NULL, NULL, as.raw(4)), c(1, NA, 3))
  )

  # Columns with offsets of their own, inside a sliced struct array
  columns <- lapply(
    array$children,
    nanoarrow::nanoarrow_array_modify,
    list(offset = 1, length = 4)
  )
  sliced <- nanoarrow::nanoarrow_array_modify(
    array,
    list(offset = 2, length = 2, children = columns)
  )
  expect_identical(
    values(sliced),
    expected(c(40L, 50L), c("", "e"), c(1L, NA), list(as.raw(4), as.raw(5)), 3:4)
  )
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

  # A nested data frame, a struct column
  params <- data.frame(b = 1)
  params$a <- data.frame(y = 1L)
  params$b <- NULL
  stream <- nanoarrow::as_nanoarrow_array_stream(params)
  expect_error(
    bind_arrow_stream(res, stream),
    "Can't bind parameter 1 ($a) of Arrow type struct<y: int32>.",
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
  expect_identical(nanoarrow::convert_array_stream(stream)$a, data.frame(y = 1L))
  dbClearResult(res)
})

test_that("a column of a type that can't be bound keeps the previous bind, as with dbBind()", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a, b)")
  res <- dbSendStatement(con, "INSERT INTO t VALUES ($a, $b)")
  withr::defer(if (dbIsValid(res)) dbClearResult(res))

  decimal <- nanoarrow::nanoarrow_array_init(
    nanoarrow::na_struct(list(
      a = nanoarrow::na_int32(),
      b = nanoarrow::na_decimal128(10, 2)
    ))
  )
  cases <- list(
    list(dbBind, list(a = 1:2, b = list(as.raw(1), 1))),
    list(dbBind, list(a = 1:2, b = c(1i, 2i))),
    list(bind_arrow_stream, decimal)
  )
  for (case in cases) {
    bind <- case[[1]]
    bind(res, data.frame(a = 1:2, b = c("x", "y")))
    expect_error(bind(res, case[[2]]), class = "RSQLite_error_error")
    expect_true(dbHasCompleted(res))
    expect_equal(dbGetRowsAffected(res), 2L)
  }
  dbClearResult(res)
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 6L)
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

  # A type that can't be bound, while another result of the connection reads,
  # which would make the bind read the stream to the end first;
  # every type of a stream of RSQLite can be bound
  other <- local_second_result(con, "SELECT a FROM t")
  expect_identical(dbFetch(other, n = 1), data.frame(a = 1L))
  params <- data.frame(a = 1:3)
  params$d <- data.frame(y = 1:3)
  stream <- nanoarrow::as_nanoarrow_array_stream(params)
  res <- dbSendStatement(con, "INSERT INTO t (a, d) VALUES ($a, $d)")
  expect_error(
    bind_arrow_stream(res, stream),
    "Can't bind parameter 2 ($d) of Arrow type struct<y: int32>.",
    fixed = TRUE,
    class = "RSQLite_error"
  )
  expect_identical(nanoarrow::convert_array_stream(stream), params)
  expect_identical(dbFetch(other), data.frame(a = 2:3))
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
    "Can't bind parameter 1 ($x) in row 1: the offsets of its value point outside the data.",
    fixed = TRUE,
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
