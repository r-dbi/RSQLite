# The `schema` argument of the DBI Arrow methods,
# see the "Requested types" section of ?"SQLiteResultArrow-class"
# and resolve_arrow_schema()

test_that("a schema with names requests the types of those columns, the others are inferred", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "SELECT 1 AS a, 'x' AS b, 2.5 AS c, 3 AS d"
  schema <- nanoarrow::na_struct(list(c = nanoarrow::na_float(), a = nanoarrow::na_int16()))
  formats <- c(a = "s", b = "u", c = "f", d = "i")

  res <- dbSendQueryArrow(con, sql, schema = schema)
  chunk <- dbFetchArrowChunk(res)
  expect_identical(arrow_formats(chunk), formats)
  expect_identical(
    as.data.frame(chunk),
    data.frame(a = 1L, b = "x", c = 2.5, d = 3L)
  )
  dbClearResult(res)

  stream <- dbGetQueryArrow(con, sql, schema = schema)
  expect_identical(schema_formats(stream$get_schema()), formats)
  stream$release()

  res <- dbSendQueryArrow(con, sql, schema = schema)
  stream <- dbFetchArrow(res)
  expect_identical(schema_formats(stream$get_schema()), formats)
  stream$release()
  dbClearResult(res)
})

test_that("a schema matches names that aren't ASCII", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  name <- "\u00e4\u00df"
  schema <- nanoarrow::na_struct(stats::setNames(list(nanoarrow::na_int8()), name))
  stream <- dbGetQueryArrow(con, paste0('SELECT 1 AS "', name, '", 2 AS b'), schema = schema)
  expect_identical(unname(schema_formats(stream$get_schema())), c("c", "i"))
  stream$release()
})

test_that("a schema without names requests the types of all columns by position", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  schema <- nanoarrow::na_struct(list(nanoarrow::na_uint8(), nanoarrow::na_large_string()))
  stream <- dbGetQueryArrow(con, "SELECT 1 AS a, 'x' AS b", schema = schema)
  out <- stream$get_next()
  stream$release()
  # The columns keep their names
  expect_identical(arrow_formats(out), c(a = "C", b = "U"))
  expect_identical(as.data.frame(out), data.frame(a = 1L, b = "x"))
})

test_that("a schema with no fields requests no types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  stream <- dbGetQueryArrow(con, "SELECT 1 AS a, 'x' AS b", schema = nanoarrow::na_struct(list()))
  expect_identical(schema_formats(stream$get_schema()), c(a = "i", b = "u"))
  stream$release()
})

test_that("a schema is anything that nanoarrow converts to a schema", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  schema <- nanoarrow::infer_nanoarrow_schema(data.frame(a = 1, b = "x"))
  stream <- dbGetQueryArrow(con, "SELECT 1 AS a, 2 AS b", schema = schema)
  chunk <- expect_warnings(
    stream$get_next(),
    "Column `b`: 1 value of type integer converted to utf8"
  )
  stream$release()
  expect_identical(arrow_formats(chunk), c(a = "g", b = "u"))

  # Also a nanoarrow_vctr, through its method of as_nanoarrow_schema()
  skip_if_not("nanoarrow_vctr" %in% getNamespaceExports("nanoarrow"))
  vctr <- nanoarrow::nanoarrow_vctr(nanoarrow::na_struct(list(b = nanoarrow::na_int8())))
  stream <- dbGetQueryArrow(con, "SELECT 1 AS a, 2 AS b", schema = vctr)
  expect_identical(schema_formats(stream$get_schema()), c(a = "i", b = "c"))
  stream$release()
})

test_that("a column can be requested as each supported type", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE v (i INTEGER, r REAL, s TEXT, b BLOB, d TEXT, ts TEXT, tm TEXT)")
  dbExecute(con, paste(
    "INSERT INTO v VALUES",
    "(1, 1.5, 'abc', x'0102', '2020-01-02', '2020-01-02 03:04:05', '03:04:05'),",
    "(NULL, NULL, NULL, NULL, NULL, NULL, NULL)"
  ))
  types <- list(
    i8 = list("i", nanoarrow::na_int8(), "c"),
    i16 = list("i", nanoarrow::na_int16(), "s"),
    i32 = list("i", nanoarrow::na_int32(), "i"),
    i64 = list("i", nanoarrow::na_int64(), "l"),
    u8 = list("i", nanoarrow::na_uint8(), "C"),
    u16 = list("i", nanoarrow::na_uint16(), "S"),
    u32 = list("i", nanoarrow::na_uint32(), "I"),
    u64 = list("i", nanoarrow::na_uint64(), "L"),
    bl = list("i", nanoarrow::na_bool(), "b"),
    nul = list("i", nanoarrow::na_na(), "n"),
    f32 = list("r", nanoarrow::na_float(), "f"),
    f64 = list("r", nanoarrow::na_double(), "g"),
    str = list("s", nanoarrow::na_string(), "u"),
    lstr = list("s", nanoarrow::na_large_string(), "U"),
    bin = list("b", nanoarrow::na_binary(), "z"),
    lbin = list("b", nanoarrow::na_large_binary(), "Z"),
    d32 = list("d", nanoarrow::na_date32(), "tdD"),
    d64 = list("d", nanoarrow::na_date64(), "tdm"),
    t32s = list("tm", nanoarrow::na_time32("s"), "tts"),
    t32ms = list("tm", nanoarrow::na_time32("ms"), "ttm"),
    t64us = list("tm", nanoarrow::na_time64("us"), "ttu"),
    t64ns = list("tm", nanoarrow::na_time64("ns"), "ttn"),
    tss = list("ts", nanoarrow::na_timestamp("s"), "tss:"),
    tsms = list("ts", nanoarrow::na_timestamp("ms", "Europe/Vienna"), "tsm:Europe/Vienna"),
    tsus = list("ts", nanoarrow::na_timestamp("us", "UTC"), "tsu:UTC"),
    tsns = list("ts", nanoarrow::na_timestamp("ns", "UTC"), "tsn:UTC"),
    durs = list("tm", nanoarrow::na_duration("s"), "tDs"),
    durns = list("tm", nanoarrow::na_duration("ns"), "tDn")
  )
  sql <- paste0(
    "SELECT ",
    paste(vapply(types, `[[`, "", 1), "AS", names(types), collapse = ", "),
    " FROM v ORDER BY rowid"
  )
  schema <- nanoarrow::na_struct(lapply(types, `[[`, 2))

  res <- dbSendQueryArrow(con, sql, schema = schema)
  chunk <- expect_warnings(
    dbFetchArrowChunk(res),
    "Column `nul`: 1 value of type integer in a column of the null type, NULL is returned"
  )
  dbClearResult(res)
  expect_valid_chunk(chunk)
  expect_identical(arrow_formats(chunk), vapply(types, `[[`, "", 3))

  formats <- arrow_formats(chunk)
  values <- lapply(names(formats), function(name) {
    array <- chunk$children[[name]]
    switch(formats[[name]],
      n = rep(NA_character_, array$length),
      b = as.character(nanoarrow::convert_array(array, logical())),
      u = ,
      U = nanoarrow::convert_array(array, character()),
      z = ,
      Z = vapply(nanoarrow::convert_array(array, blob::blob()), function(x) {
        if (is.null(x)) NA_character_ else paste(x, collapse = "")
      }, ""),
      f = ,
      g = as.character(nanoarrow::convert_array(array, double())),
      arrow_units(array)
    )
  })
  names(values) <- names(formats)
  first <- vapply(values, `[[`, "", 1)
  expect_identical(first, c(
    i8 = "1", i16 = "1", i32 = "1", i64 = "1", u8 = "1", u16 = "1", u32 = "1", u64 = "1",
    bl = "TRUE", nul = NA, f32 = "1.5", f64 = "1.5",
    str = "abc", lstr = "abc", bin = "0102", lbin = "0102",
    d32 = "18263", d64 = "1577923200000",
    t32s = "11045", t32ms = "11045000", t64us = "11045000000", t64ns = "11045000000000",
    tss = "1577934245", tsms = "1577934245000", tsus = "1577934245000000", tsns = "1577934245000000000",
    durs = "11045", durns = "11045000000000"
  ))
  expect_true(all(is.na(vapply(values, `[[`, "", 2))))

  # The stream builds the same types
  stream <- dbGetQueryArrow(con, sql, schema = schema)
  expect_identical(schema_formats(stream$get_schema()), vapply(types, `[[`, "", 3))
  stream$release()
})

test_that("values that a requested type can't hold warn as in later chunks", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "300", "2.5", "'7x'"))
  res <- dbSendQueryArrow(
    con,
    "SELECT x FROM t ORDER BY id",
    schema = nanoarrow::na_struct(list(x = nanoarrow::na_uint8()))
  )
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  chunk <- expect_warnings(dbFetchArrowChunk(res), c(
    "Column `x`: 1 value of type text converted to uint8",
    "Column `x`: 1 value of type real truncated to uint8",
    "Column `x`: 1 value of type integer out of the range of uint8, NULL is returned"
  ))
  expect_equal(as.data.frame(chunk)$x, c(1L, NA, 2L, 7L))
})

test_that("a requested type replaces int32 for integers that fit and `bigint`", {
  skip_if_not_installed("nanoarrow")
  sql <- "SELECT 1 AS a, 2 AS b, 2.5 AS c"
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int64(), c = nanoarrow::na_int32()))

  con <- local_arrow_con()
  stream <- expect_warnings(
    dbGetQueryArrow(con, sql, schema = schema),
    character()
  )
  # b is inferred as without a schema: int32, as its integers fit
  out <- expect_warnings(stream$get_next(), "Column `c`: 1 value of type real truncated to int32")
  stream$release()
  expect_identical(arrow_formats(out), c(a = "l", b = "i", c = "i"))

  con <- local_arrow_con(bigint = "character")
  stream <- dbGetQueryArrow(
    con,
    "SELECT 9007199254740993 AS a, 9007199254740993 AS b",
    schema = nanoarrow::na_struct(list(a = nanoarrow::na_int64()))
  )
  out <- stream$get_next()
  stream$release()
  expect_identical(arrow_formats(out), c(a = "l", b = "u"))
  expect_identical(nanoarrow::convert_array(out$children$b, character()), "9007199254740993")
})

test_that("requested types hold for later chunks and new executions", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- paste(
    "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < ? + 70000)",
    "SELECT x, x AS y FROM s"
  )
  res <- dbSendQueryArrow(
    con,
    sql,
    params = list(0),
    schema = nanoarrow::na_struct(list(x = nanoarrow::na_int64()))
  )
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  first <- expect_warnings(dbFetchArrowChunk(res))
  expect_identical(arrow_formats(first), c(x = "l", y = "i"))
  expect_identical(first$length, 65536L)
  second <- expect_warnings(dbFetchArrowChunk(res))
  expect_identical(arrow_formats(second), c(x = "l", y = "i"))
  expect_identical(second$length, 4464L)

  # A new execution requests them again
  dbBind(res, list(-69998))
  chunk <- dbFetchArrowChunk(res)
  expect_identical(arrow_formats(chunk), c(x = "l", y = "i"))
  expect_identical(chunk$length, 2L)
  dbBind(res, list(-69998))
  stream <- dbFetchArrow(res)
  expect_identical(schema_formats(stream$get_schema()), c(x = "l", y = "i"))
  stream$release()
})

test_that("a schema of a later fetch replaces the request, and must match the fixed types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  sql <- "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < ?) SELECT x, x AS y FROM s"
  res <- dbSendQueryArrow(con, sql, params = list(70000))
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  int8 <- nanoarrow::na_struct(list(x = nanoarrow::na_int8()))

  first <- suppressWarnings(dbFetchArrowChunk(res, schema = int8))
  expect_identical(arrow_formats(first), c(x = "c", y = "i"))

  # Other types for the columns it names are refused, and leave the result as it was
  expect_snapshot(error = TRUE, {
    dbFetchArrowChunk(res, schema = nanoarrow::na_struct(list(x = nanoarrow::na_int16())))
    dbFetchArrow(res, schema = nanoarrow::na_struct(list(y = nanoarrow::na_int64())))
  })
  expect_identical(dbGetRowCount(res), 65536L)

  # The types it has fixed pass, also for a column that it didn't request
  stream <- dbFetchArrow(res, schema = nanoarrow::na_struct(list(y = nanoarrow::na_int32())))
  second <- suppressWarnings(stream$get_next())
  stream$release()
  expect_identical(arrow_formats(second), c(x = "c", y = "i"))
  expect_identical(second$length, 4464L)

  # The last request holds for a new execution
  dbBind(res, list(2))
  expect_identical(
    arrow_formats(suppressWarnings(dbFetchArrowChunk(res))),
    c(x = "i", y = "i")
  )
})

test_that("while a stream exists before the first chunk, a schema must request its types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:3, b = c("x", "y", "z")))

  # A stream without a request: another one is refused, the stream reads on
  res <- local_arrow_query(con, "SELECT * FROM t")
  stream <- dbFetchArrow(res)
  expect_snapshot(error = TRUE, {
    dbFetchArrow(res, schema = nanoarrow::na_struct(list(b = nanoarrow::na_large_string())))
  })
  expect_identical(arrow_formats(stream$get_next()), c(a = "i", b = "u"))
  expect_identical(arrow_formats(dbFetchArrowChunk(res)), c(a = "i", b = "u"))
  expect_identical(dbColumnInfo(res)$type, c("integer", "character"))
  stream$release()
  dbClearResult(res)

  # A stream with a request: another one is refused, the same passes
  int8 <- nanoarrow::na_struct(list(a = nanoarrow::na_int8()))
  res <- dbSendQueryArrow(con, "SELECT * FROM t WHERE a > ?", params = list(0))
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  stream <- dbFetchArrow(res, schema = int8)
  expect_error(
    dbFetchArrowChunk(res, schema = nanoarrow::na_struct(list(a = nanoarrow::na_int16()))),
    "as for column 1 (`a`)",
    fixed = TRUE,
    class = "RSQLite_error_schema"
  )
  expect_error(
    dbFetchArrowChunk(res, schema = nanoarrow::na_struct(list(b = nanoarrow::na_string()))),
    "as for column 1 (`a`)",
    fixed = TRUE,
    class = "RSQLite_error_schema"
  )
  expect_identical(arrow_formats(stream$get_next()), c(a = "c", b = "u"))
  expect_identical(arrow_formats(dbFetchArrowChunk(res, schema = int8)), c(a = "c", b = "u"))
  stream$release()

  # Once the stream is released, nothing fixed types of a new execution yet
  dbBind(res, list(0))
  expect_identical(
    arrow_formats(dbFetchArrowChunk(res, schema = nanoarrow::na_struct(list(a = nanoarrow::na_int16())))),
    c(a = "s", b = "u")
  )
})

test_that("the result keeps the requested types, not the schema", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int8()))
  res <- dbSendQueryArrow(con, "SELECT 1 AS a UNION ALL SELECT 2", schema = schema)
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  nanoarrow::nanoarrow_pointer_release(schema)
  expect_identical(arrow_formats(dbFetchArrowChunk(res)), c(a = "c"))
  dbClearResult(res)

  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int8()))
  res <- dbSendQueryArrow(con, "SELECT 1 AS a UNION ALL SELECT 2", schema = schema)
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  moved <- nanoarrow::nanoarrow_allocate_schema()
  nanoarrow::nanoarrow_pointer_move(schema, moved)
  nanoarrow::nanoarrow_pointer_release(moved)
  stream <- dbFetchArrow(res)
  expect_identical(schema_formats(stream$get_schema()), c(a = "c"))
  stream$release()
})

test_that("dbReadTableArrow() requests types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:3, b = c("x", "y", "z")))
  stream <- dbReadTableArrow(con, "t", schema = nanoarrow::na_struct(list(a = nanoarrow::na_int8())))
  expect_identical(schema_formats(stream$get_schema()), c(a = "c", b = "u"))
  expect_identical(as.data.frame(stream), data.frame(a = 1:3, b = c("x", "y", "z")))
  stream <- dbReadTableArrow(con, Id(table = "t"))
  expect_identical(schema_formats(stream$get_schema()), c(a = "i", b = "u"))
  stream$release()
})

test_that("the read methods refuse arguments they don't use", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1))
  res <- local_arrow_query(con, "SELECT 1 AS a")
  expect_snapshot(error = TRUE, {
    dbSendQueryArrow(con, "SELECT 1", schmea = NULL)
    dbGetQueryArrow(con, "SELECT 1", schmea = NULL)
    dbReadTableArrow(con, "t", schmea = NULL)
    dbFetchArrow(res, schmea = NULL)
    dbFetchArrowChunk(res, schmea = NULL)
  })
  dbClearResult(res)

  # DBI documents `immediate`, which SQLite doesn't need
  stream <- dbGetQueryArrow(con, "SELECT 1 AS a", immediate = TRUE)
  expect_identical(as.data.frame(stream), data.frame(a = 1L))
})

test_that("a cleared result fails the same way with a schema", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- dbSendQueryArrow(con, "SELECT 1 AS a")
  dbClearResult(res)
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int8()))
  without <- tryCatch(dbFetchArrowChunk(res), error = identity)
  with <- tryCatch(dbFetchArrowChunk(res, schema = schema), error = identity)
  expect_identical(class(with), class(without))
  expect_identical(conditionMessage(with), conditionMessage(without))
})

test_that("a schema that the result can't take fails before any row is read", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  # Reading a row would fail, at the bind that runs the statement
  sql <- "SELECT json(?) AS a, 2 AS b, 3 AS b2"
  int8 <- nanoarrow::na_int8()

  expect_error(dbSendQueryArrow(con, sql, params = list("{")), class = "RSQLite_error")
  expect_snapshot(error = TRUE, {
    dbSendQueryArrow(con, sql, params = list("{"), schema = "x")
    dbSendQueryArrow(con, sql, params = list("{"), schema = int8)
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(int8, int8)))
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(a = int8, int8)))
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(a = int8, z = int8, y = int8)))
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(b = int8, b = int8)))
    dbSendQueryArrow(con, "SELECT 1 AS a, 2 AS a", schema = nanoarrow::na_struct(list(a = int8)))
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(b = nanoarrow::na_half_float())))
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(b = nanoarrow::na_decimal128(10, 2))))
    dbGetQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(z = int8)))
  })

  expect_error(
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(z = int8))),
    class = "RSQLite_error_schema"
  )
  expect_error(
    dbSendQueryArrow(con, sql, params = list("{"), schema = nanoarrow::na_struct(list(a = nanoarrow::na_half_float()))),
    class = "RSQLite_error_schema"
  )

  # No result stays open
  expect_null(con@ref$result)
  expect_warnings(expect_identical(dbGetQuery(con, "SELECT 1 AS x")$x, 1L))
})

test_that("only the requested types count, not nullability or metadata", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  child <- nanoarrow::na_int8(nullable = FALSE)
  child$metadata <- list(key = "value")
  schema <- nanoarrow::na_struct(list(x = child))
  schema$metadata <- list(other = "value")

  stream <- dbGetQueryArrow(con, "SELECT NULL AS x", schema = schema)
  out_schema <- stream$get_schema()
  chunk <- stream$get_next()
  stream$release()
  out <- out_schema$children$x
  expect_identical(out$format, "c")
  # Always nullable, without the metadata
  expect_identical(out$flags, 2L)
  expect_length(out$metadata, 0)
  expect_length(out_schema$metadata, 0)
  expect_identical(as.data.frame(chunk)$x, NA_integer_)
})

test_that("dbColumnInfo() returns the R types of the requested types", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- dbSendQueryArrow(
    con,
    "SELECT 1 AS a, 1 AS b, 1 AS c, '2020-01-02' AS d, 'x' AS e, 1 AS f",
    schema = nanoarrow::na_struct(list(
      a = nanoarrow::na_int64(),
      b = nanoarrow::na_bool(),
      c = nanoarrow::na_float(),
      d = nanoarrow::na_date32(),
      e = nanoarrow::na_large_string()
    ))
  )
  withr::defer(if (dbIsValid(res)) dbClearResult(res))
  info <- dbColumnInfo(res)
  expect_identical(info$name, c("a", "b", "c", "d", "e", "f"))
  expect_identical(info$type, c("double", "logical", "double", "Date", "character", "integer"))

  # Without losing the first chunk
  df <- as.data.frame(dbFetchArrowChunk(res))
  expect_identical(df$b, TRUE)
  expect_identical(df$d, as.Date("2020-01-02"))
})

test_that("a stream with requested types can be read on another thread", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("1", "300", "2.5", "NULL"))
  schema <- nanoarrow::na_struct(list(x = nanoarrow::na_uint8()))
  res <- dbSendQueryArrow(con, "SELECT x, x AS y FROM t ORDER BY id", schema = schema)
  withr::defer(if (dbIsValid(res)) dbClearResult(res))

  stream <- dbFetchArrow(res)
  # The warnings come on R's main thread, at its next call on the result
  out <- expect_warnings(stream_on_thread(stream, "read"))
  expect_identical(out$code, 0L)
  # y is inferred: a real in the first chunk makes it double
  expect_identical(schema_formats(out$schema), c(x = "C", y = "g"))
  values <- nanoarrow::convert_array(out$chunks[[1]])
  expect_identical(values$x, c(1L, NA, 2L, NA))
  expect_identical(values$y, c(1, 300, 2.5, NA))
  expect_warnings(dbHasCompleted(res), c(
    "Column `x`: 1 value of type real truncated to uint8",
    "Column `x`: 1 value of type integer out of the range of uint8, NULL is returned"
  ))
  stream$release()

  dbClearResult(res)

  # Also the stream of dbGetQueryArrow(), whose warnings come with its release
  stream <- dbGetQueryArrow(con, "SELECT x FROM t ORDER BY id", schema = schema)
  out <- expect_warnings(stream_on_thread(stream, "read"))
  expect_identical(schema_formats(out$schema), c(x = "C"))
  expect_warnings(stream$release(), c(
    "Column `x`: 1 value of type real truncated to uint8",
    "Column `x`: 1 value of type integer out of the range of uint8, NULL is returned"
  ))
})
