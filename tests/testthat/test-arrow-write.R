# dbCreateTableArrow(), dbAppendTableArrow() and dbWriteTableArrow(),
# see the section "Writing tables" of ?"SQLiteResultArrow-class"

test_that("the column types are those of dbCreateTable(), except INTEGER for 64-bit integers", {
  skip_if_not_installed("nanoarrow")
  schema <- nanoarrow::na_struct(list(
    i8 = nanoarrow::na_int8(),
    u16 = nanoarrow::na_uint16(),
    i32 = nanoarrow::na_int32(),
    u32 = nanoarrow::na_uint32(),
    i64 = nanoarrow::na_int64(),
    u64 = nanoarrow::na_uint64(),
    b = nanoarrow::na_bool(),
    h = nanoarrow::na_half_float(),
    d = nanoarrow::na_double(),
    s = nanoarrow::na_large_string(),
    bin = nanoarrow::na_binary(),
    n = nanoarrow::na_na(),
    dict = nanoarrow::na_dictionary(nanoarrow::na_string(), nanoarrow::na_int8()),
    dict64 = nanoarrow::na_dictionary(nanoarrow::na_int64()),
    dec = nanoarrow::na_decimal128(10, 2),
    d32 = nanoarrow::na_date32(),
    d64 = nanoarrow::na_date64(),
    t32 = nanoarrow::na_time32("ms"),
    t64 = nanoarrow::na_time64("us"),
    ts = nanoarrow::na_timestamp("ms", "UTC"),
    du = nanoarrow::na_duration("ms")
  ))
  integers <- c("u32", "i64", "u64", "dict64")
  temporal <- c("d32", "d64", "t32", "t64", "ts")
  for (extended_types in c(FALSE, TRUE)) {
    con <- local_arrow_con(extended_types = extended_types)
    expect_invisible(dbCreateTableArrow(con, "t", schema))
    dbCreateTable(con, "ref", nanoarrow::infer_nanoarrow_ptype(schema))
    types <- dbGetQuery(con, "SELECT name, type FROM pragma_table_info('t')")
    ref <- dbGetQuery(con, "SELECT name, type FROM pragma_table_info('ref')")
    expect_identical(types$name, names(schema$children))
    expected <- ref$type
    expected[types$name %in% integers] <- "INTEGER"
    expect_identical(types$type, expected)
    expect_identical(
      types$type[types$name %in% temporal],
      if (extended_types) {
        c("DATE", "TIMESTAMP", "TIME", "TIME", "TIMESTAMP")
      } else {
        rep("REAL", 5)
      }
    )
  }

  # Also from a stream, which keeps its data, an array and a data frame
  con <- local_arrow_con()
  stream <- nanoarrow::as_nanoarrow_array_stream(data.frame(a = 1L, b = "x"))
  dbCreateTableArrow(con, "s", stream)
  expect_identical(as.data.frame(stream), data.frame(a = 1L, b = "x"))
  dbCreateTableArrow(con, "a", nanoarrow::as_nanoarrow_array(data.frame(a = 1L)))
  dbCreateTableArrow(con, "df", data.frame(a = 1.5), temporary = TRUE)
  expect_identical(
    dbGetQuery(con, "SELECT name, type FROM pragma_table_info('s')")$type,
    c("INTEGER", "TEXT")
  )
  expect_identical(dbReadTable(con, "a"), data.frame(a = integer()))
  expect_identical(dbReadTable(con, "df"), data.frame(a = numeric()))
})

test_that("values of each type round-trip to SQLite and back to Arrow and data frames", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  df <- data.frame(
    i = c(1L, NA, -3L),
    d = c(1.5, NA, -2),
    s = c("ä", NA, ""),
    l = c(TRUE, NA, FALSE)
  )
  df$b <- blob::blob(as.raw(1:2), NULL, raw())
  stream <- nanoarrow::as_nanoarrow_array_stream(df)
  expect_invisible(expect_true(dbWriteTableArrow(con, "t", stream)))

  out <- dbReadTable(con, "t")
  expected <- df
  expected$l <- as.integer(df$l)
  expect_identical(out, expected)
  expect_identical(
    dbGetQuery(con, "SELECT typeof(i), typeof(d), typeof(s), typeof(l), typeof(b) FROM t")[1, ],
    data.frame(
      `typeof(i)` = "integer", `typeof(d)` = "real", `typeof(s)` = "text",
      `typeof(l)` = "integer", `typeof(b)` = "blob",
      check.names = FALSE
    )
  )

  # The Arrow types of the read path, and the values once more
  stream <- dbReadTableArrow(con, "t")
  chunk <- stream$get_next()
  stream$release()
  expect_identical(
    unname(arrow_formats(chunk)),
    c("i", "g", "u", "i", "z")
  )
  expect_identical(nanoarrow::convert_array(chunk)$s, df$s)

  # 64-bit integers keep their values beyond double precision,
  # here from an int64 column of RSQLite's read path
  big <- fetch_arrow_all(
    con,
    "SELECT 4611686018427387905 AS x UNION ALL SELECT NULL UNION ALL SELECT -2"
  )
  expect_identical(arrow_formats(big), c(x = "l"))
  dbWriteTableArrow(con, "big", big)
  expect_identical(
    dbGetQuery(con, "SELECT CAST(x AS TEXT) AS x, typeof(x) AS t FROM big"),
    data.frame(x = c("4611686018427387905", NA, "-2"), t = c("integer", "null", "integer"))
  )
  chunk <- dbFetchArrowChunk(local_arrow_query(con, "SELECT x FROM big"))
  expect_identical(arrow_formats(chunk), c(x = "l"))
  expect_identical(arrow_hex64(chunk$children$x), arrow_hex64(big$children$x))
})

test_that("NULLs, null rows and the null type insert NULL", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  array <- nanoarrow::nanoarrow_array_modify(
    arrow_struct(a = nanoarrow::as_nanoarrow_array(1:3), n = arrow_null_array(3)),
    list(buffers = list(arrow_validity(c(TRUE, FALSE, TRUE))), null_count = 1)
  )
  dbWriteTableArrow(con, "t", array)
  expect_identical(
    dbGetQuery(con, "SELECT name, type FROM pragma_table_info('t')")$type,
    c("INTEGER", "INTEGER")
  )
  # A null row of the struct array binds NULL to every column
  expect_identical(
    dbGetQuery(con, "SELECT a, typeof(n) AS n FROM t"),
    data.frame(a = c(1L, NA, 3L), n = "null")
  )
})

test_that("dictionaries insert the values that their indices point to", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  values <- nanoarrow::as_nanoarrow_array(c("x", NA, "z"))
  dict <- arrow_dictionary_array(c(2, 0, NA, 1, 2), values, nanoarrow::na_int8(), 1)
  dict64 <- arrow_dictionary_array(
    c(0, 1, 1, NA, 0),
    arrow_int_array(c(2^60, -1), nanoarrow::na_int64(), 8),
    nanoarrow::na_uint16(),
    2
  )
  dbWriteTableArrow(con, "t", arrow_struct(s = dict, i = dict64))
  expect_identical(
    dbGetQuery(con, "SELECT name, type FROM pragma_table_info('t')")$type,
    c("TEXT", "INTEGER")
  )
  expect_identical(
    dbGetQuery(con, "SELECT s, CAST(i AS TEXT) AS i FROM t"),
    data.frame(
      s = c("z", "x", NA, NA, "z"),
      i = c("1152921504606846976", "-1", "-1", NA, "1152921504606846976")
    )
  )
})

test_that("dates, times and timestamps round-trip with and without extended types", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("hms")
  df <- data.frame(
    d = as.Date(c("2020-01-01", NA, "1811-11-11")),
    t = hms::hms(c(1.5, NA, 86399)),
    ts = .POSIXct(c(0.5, NA, -1e9), tz = "UTC")
  )
  for (extended_types in c(FALSE, TRUE)) {
    con <- local_arrow_con(extended_types = extended_types)
    dbWriteTableArrow(con, "t", df)
    expect_identical(
      dbGetQuery(con, "SELECT name, type FROM pragma_table_info('t')")$type,
      if (extended_types) c("DATE", "TIME", "TIMESTAMP") else rep("REAL", 3)
    )
    # The numbers that dbWriteTable() stores for the data frame
    dbWriteTable(con, "ref", df)
    expect_identical(
      dbGetQuery(con, "SELECT * FROM t"),
      dbGetQuery(con, "SELECT * FROM ref")
    )

    stream <- dbReadTableArrow(con, "t")
    chunk <- stream$get_next()
    stream$release()
    if (extended_types) {
      expect_identical(unname(arrow_formats(chunk)), c("tdD", "ttu", "tsu:UTC"))
      out <- as.data.frame(chunk)
      expect_identical(out$d, df$d)
      expect_equal(as.numeric(out$t), as.numeric(df$t))
      expect_equal(as.numeric(out$ts), as.numeric(df$ts))
    } else {
      expect_identical(unname(arrow_formats(chunk)), c("g", "g", "g"))
    }
  }
})

test_that("dbAppendTableArrow() inserts by column name and returns the row count", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a INTEGER, b TEXT, c REAL DEFAULT 9)")
  rows <- dbAppendTableArrow(con, "t", data.frame(b = c("x", "y"), a = 1:2))
  expect_identical(rows, 2L)
  expect_identical(
    dbReadTable(con, "t"),
    data.frame(a = 1:2, b = c("x", "y"), c = 9)
  )
  # Column names match without regard to case, as in SQL
  expect_identical(dbAppendTableArrow(con, "t", data.frame(C = 1.5)), 1L)

  # The rows of all chunks, none from an empty stream
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_int32()))
  arrays <- list(
    nanoarrow::as_nanoarrow_array(data.frame(a = 3:4)),
    nanoarrow::as_nanoarrow_array(data.frame(a = integer())),
    nanoarrow::as_nanoarrow_array(data.frame(a = 5L))
  )
  expect_identical(
    dbAppendTableArrow(con, "t", nanoarrow::basic_array_stream(arrays)),
    3L
  )
  expect_identical(
    dbAppendTableArrow(con, "t", nanoarrow::basic_array_stream(list(), schema = schema)),
    0L
  )
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 6L)

  # A column that the table doesn't have fails before the stream is read
  stream <- nanoarrow::as_nanoarrow_array_stream(data.frame(a = 1L, z = 2L))
  expect_error(
    dbAppendTableArrow(con, "t", stream),
    "table t has no column named z",
    class = "RSQLite_error"
  )
  expect_identical(as.data.frame(stream), data.frame(a = 1L, z = 2L))
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 6L)
})

test_that("a stream that fails mid-way leaves the table unchanged", {
  skip_if_not_installed("nanoarrow")
  # A stream of another connection in chunks of two rows, whose fifth row fails
  source_stream <- function(frame = parent.frame()) {
    source_con <- local_json_error_at_5(frame = frame)
    res <- local_arrow_result(source_con, "SELECT length(json(v)) AS a FROM t1", envir = frame)
    read_arrow_stream(res, 2)
  }
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 10L))

  expect_error(
    dbAppendTableArrow(con, "t", source_stream()),
    "malformed JSON",
    class = "RSQLite_error"
  )
  expect_identical(dbReadTable(con, "t"), data.frame(a = 10L))
  expect_false(sqliteIsTransacting(con))

  expect_error(dbWriteTableArrow(con, "t", source_stream(), append = TRUE), "malformed JSON")
  expect_error(dbWriteTableArrow(con, "t", source_stream(), overwrite = TRUE), "malformed JSON")
  expect_identical(dbReadTable(con, "t"), data.frame(a = 10L))
  expect_error(dbWriteTableArrow(con, "new", source_stream()), "malformed JSON")
  expect_false(dbExistsTable(con, "new"))
  expect_false(sqliteIsTransacting(con))

  # Also for a constraint in the second chunk, and inside a transaction,
  # which keeps its own rows
  dbExecute(con, "CREATE UNIQUE INDEX t_a ON t (a)")
  stream <- nanoarrow::basic_array_stream(list(
    nanoarrow::as_nanoarrow_array(data.frame(a = 1:2)),
    nanoarrow::as_nanoarrow_array(data.frame(a = c(3L, 10L)))
  ))
  dbBegin(con)
  dbExecute(con, "INSERT INTO t VALUES (20)")
  expect_error(
    dbAppendTableArrow(con, "t", stream),
    class = "RSQLite_error_constraint"
  )
  expect_true(sqliteIsTransacting(con))
  dbCommit(con)
  expect_identical(dbReadTable(con, "t"), data.frame(a = c(10L, 20L)))
})

test_that("a stream of the table that it is appended to inserts the rows that were there", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:3))

  # dbReadTableArrow() and dbGetQueryArrow() leave their results to the stream,
  # which another statement of the connection reads:
  # the stream is read to its end before the first row is inserted
  expect_identical(dbAppendTableArrow(con, "t", dbReadTableArrow(con, "t")), 3L)
  expect_identical(dbReadTable(con, "t")$a, c(1:3, 1:3))
  dbWriteTableArrow(con, "t", dbGetQueryArrow(con, "SELECT a + 10 AS a FROM t"), append = TRUE)
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 12L)

  # The same with a first chunk read on another thread
  stream <- dbGetQueryArrow(con, "SELECT a FROM t WHERE a < 10")
  out <- stream_on_thread(stream, "get_schema")
  expect_identical(out$code, 0L)
  expect_identical(dbAppendTableArrow(con, "t", stream), 6L)
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 18L)
})

test_that("a stream of another connection may be read in part on another thread first", {
  skip_if_not_installed("nanoarrow")
  source_con <- local_arrow_con()
  dbWriteTable(source_con, "s", data.frame(a = 1:5, b = letters[1:5]))
  stream <- read_arrow_stream(
    local_arrow_result(source_con, "SELECT a, b FROM s ORDER BY a"),
    2
  )
  out <- stream_on_thread(stream, "get_next")
  expect_identical(out$code, 0L)
  expect_identical(arrow_values(out$chunks[[1]])$a, c(1, 2))

  con <- local_arrow_con()
  expect_true(dbWriteTableArrow(con, "t", stream))
  expect_identical(
    dbReadTable(con, "t"),
    data.frame(a = 3:5, b = letters[3:5])
  )
  expect_identical(
    dbGetQuery(con, "SELECT type FROM pragma_table_info('t')")$type,
    c("INTEGER", "TEXT")
  )
})

test_that("table and column names are quoted", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  names <- c("select", "with space", "a,b", "q\"uote", "b`tick", "new\nline")
  df <- as.data.frame(setNames(as.list(seq_along(names)), names), check.names = FALSE)
  for (name in names) {
    dbWriteTableArrow(con, name, df)
    expect_identical(dbAppendTableArrow(con, name, df[rev(names)]), 1L)
    expect_identical(
      dbReadTable(con, name, check.names = FALSE),
      rbind(df, df)
    )
  }

  # A quoted name and an Id are not quoted again
  dbWriteTableArrow(con, dbQuoteIdentifier(con, "x y"), data.frame(a = 1L))
  dbAppendTableArrow(con, Id(schema = "main", table = "x y"), data.frame(a = 2L))
  dbCreateTableArrow(con, SQL('"z"'), data.frame(a = 1L))
  expect_identical(dbReadTable(con, "x y"), data.frame(a = 1:2))
  expect_true(dbExistsTable(con, "z"))
})

test_that("temporary tables", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(con))
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))

  dbWriteTableArrow(con, "t", data.frame(a = 1:2), temporary = TRUE)
  dbCreateTableArrow(con, "c", data.frame(a = 1:2), temporary = TRUE)
  expect_identical(
    dbGetQuery(con, "SELECT name FROM sqlite_temp_master ORDER BY name")$name,
    c("c", "t")
  )
  expect_identical(dbReadTable(con, "t"), data.frame(a = 1:2))
  expect_false(dbExistsTable(other, "t"))
  expect_false(dbExistsTable(other, "c"))

  # Overwritten, it stays temporary only if asked again
  dbWriteTableArrow(con, "t", data.frame(a = 3L), overwrite = TRUE, temporary = TRUE)
  expect_identical(dbReadTable(con, "t"), data.frame(a = 3L))
  expect_false(dbExistsTable(other, "t"))
  # Appended to, `temporary` doesn't matter
  dbWriteTableArrow(con, "t", data.frame(a = 4L), append = TRUE)
  expect_identical(dbReadTable(con, "t"), data.frame(a = 3:4))
  expect_false(dbExistsTable(other, "t"))
})

test_that("dbWriteTableArrow() creates, overwrites and appends as dbWriteTable() does", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTableArrow(con, "t", data.frame(a = 1L))
  expect_error(
    dbWriteTableArrow(con, "t", data.frame(a = 2L)),
    "exists in database"
  )
  dbWriteTableArrow(con, "t", data.frame(a = 2L), append = TRUE)
  expect_identical(dbReadTable(con, "t"), data.frame(a = 1:2))
  dbWriteTableArrow(con, "t", data.frame(b = "x"), overwrite = TRUE)
  expect_identical(dbReadTable(con, "t"), data.frame(b = "x"))
  dbWriteTableArrow(con, "new", data.frame(a = 1L), append = TRUE)
  expect_identical(dbReadTable(con, "new"), data.frame(a = 1L))

  # A stream of zero rows creates the table only
  schema <- nanoarrow::na_struct(list(a = nanoarrow::na_double()))
  dbWriteTableArrow(con, "empty", nanoarrow::basic_array_stream(list(), schema = schema))
  expect_identical(dbReadTable(con, "empty"), data.frame(a = numeric()))
})

test_that("a type that the Arrow bind can't bind goes through data frames as with DBI's default", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  skip_if_not_installed("bit64")
  decimal <- nanoarrow::as_nanoarrow_array(
    data.frame(x = c(1.5, 2.25), y = bit64::as.integer64(c("9007199254740993", "1"))),
    schema = nanoarrow::na_struct(list(
      x = nanoarrow::na_decimal128(10, 2),
      y = nanoarrow::na_int64()
    ))
  )
  expect_true(dbWriteTableArrow(con, "t", decimal))
  expect_identical(
    dbGetQuery(con, "SELECT name, type FROM pragma_table_info('t')")$type,
    c("REAL", "INTEGER")
  )
  expect_identical(
    dbGetQuery(con, "SELECT x, typeof(x) AS tx, typeof(y) AS ty FROM t"),
    data.frame(x = c(1.5, 2.25), tx = "real", ty = "integer")
  )
  # 64-bit integers keep their values, unlike with DBI's default
  expect_identical(
    dbGetQuery(con, "SELECT CAST(y AS TEXT) AS y FROM t")$y,
    c("9007199254740993", "1")
  )
  expect_identical(dbAppendTableArrow(con, "t", decimal), 2L)

  # In the savepoint, too
  stream <- nanoarrow::basic_array_stream(
    list(decimal, decimal),
    validate = FALSE
  )
  dbExecute(con, "DELETE FROM t")
  dbExecute(con, "CREATE UNIQUE INDEX t_x ON t (x, y)")
  expect_error(dbAppendTableArrow(con, "t", stream), "UNIQUE")
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
})

test_that("arguments that are missing or don't fit fail before any change", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  df <- data.frame(a = 1L)
  dbWriteTableArrow(con, "t", df)

  expect_error(dbCreateTableArrow(con, "u", df, fields = "x"), class = "rlib_error_dots_nonempty")
  expect_error(dbAppendTableArrow(con, "t", df, row.names = TRUE), class = "rlib_error_dots_nonempty")
  expect_error(
    dbWriteTableArrow(con, "t", df, field.types = c(a = "TEXT")),
    class = "rlib_error_dots_nonempty"
  )
  for (value in list(NA, 1L, c(TRUE, FALSE))) {
    expect_error(dbWriteTableArrow(con, "u", df, append = value), "`append` must be `TRUE` or `FALSE`.")
    expect_error(dbWriteTableArrow(con, "u", df, overwrite = value), "`overwrite` must be")
    expect_error(dbWriteTableArrow(con, "u", df, temporary = value), "`temporary` must be")
    expect_error(dbCreateTableArrow(con, "u", df, temporary = value), "`temporary` must be")
  }
  expect_error(
    dbWriteTableArrow(con, "t", df, append = TRUE, overwrite = TRUE),
    "can't both be `TRUE`"
  )
  expect_snapshot(error = TRUE, {
    dbWriteTableArrow(con, c("t", "u"), df)
    dbAppendTableArrow(con, "t", nanoarrow::as_nanoarrow_array(1:3))
    dbCreateTableArrow(con, "u", nanoarrow::na_struct(list()))
    dbWriteTableArrow(con, "t", df)
  })
  expect_error(dbAppendTableArrow(con, NA_character_, df), "Cannot pass NA")
  expect_false(dbExistsTable(con, "u"))
  expect_identical(dbReadTable(con, "t"), df)

  closed <- dbConnect(SQLite())
  dbDisconnect(closed)
  expect_error(dbAppendTableArrow(closed, "t", df))
  expect_error(dbCreateTableArrow(closed, "u", df))
  expect_error(dbWriteTableArrow(closed, "u", df))
})

test_that("a failed release leaves no transaction open, and later writes are kept", {
  skip_if_not_installed("nanoarrow")
  path <- withr::local_tempfile(fileext = ".sqlite")
  con <- dbConnect(SQLite(), path)
  withr::defer(if (dbIsValid(con)) dbDisconnect(con))
  other <- dbConnect(SQLite(), path)
  withr::defer(dbDisconnect(other))
  sqliteSetBusyHandler(con, 100L)
  dbWriteTable(con, "t", data.frame(x = 1:3))

  # A read transaction of the other connection keeps the release,
  # which commits, from getting its lock
  dbBegin(other)
  expect_identical(nrow(dbGetQuery(other, "SELECT * FROM t")), 3L)
  expect_error(
    dbAppendTableArrow(con, "t", data.frame(x = 4L)),
    "database is locked",
    class = "RSQLite_error_busy"
  )
  expect_false(sqliteIsTransacting(con))
  expect_error(
    dbWriteTableArrow(con, "u", data.frame(y = 1L)),
    "database is locked",
    class = "RSQLite_error_busy"
  )
  expect_false(sqliteIsTransacting(con))
  dbCommit(other)

  expect_identical(dbAppendTableArrow(con, "t", data.frame(x = 5:9)), 5L)
  dbWriteTableArrow(con, "u", data.frame(y = 1L))
  expect_false(sqliteIsTransacting(con))
  dbDisconnect(con)
  expect_identical(dbGetQuery(other, "SELECT count(*) AS n FROM t")$n, 8L)
  expect_true(dbExistsTable(other, "u"))
})

test_that("an error after which SQLite rolled back the transaction is raised as it is", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a INTEGER UNIQUE ON CONFLICT ROLLBACK)")
  dbExecute(con, "CREATE TABLE u (a)")
  dbExecute(con, paste(
    "CREATE TRIGGER u_check BEFORE INSERT ON u WHEN new.a < 0",
    "BEGIN SELECT RAISE(ROLLBACK, 'negative'); END"
  ))
  for (append in list(dbAppendTableArrow, function(con, name, value) {
    dbWriteTableArrow(con, name, value, append = TRUE)
  })) {
    expect_error(
      append(con, "t", data.frame(a = c(1L, 1L))),
      "UNIQUE constraint failed: t.a",
      class = "RSQLite_error_constraint"
    )
    expect_false(sqliteIsTransacting(con))
    expect_error(append(con, "u", data.frame(a = c(1L, -1L))), "negative")
    expect_false(sqliteIsTransacting(con))

    # Also inside a transaction of the caller, which SQLite ends
    dbBegin(con)
    dbExecute(con, "INSERT INTO u VALUES (9)")
    expect_error(append(con, "u", data.frame(a = -1L)), "negative")
    expect_false(sqliteIsTransacting(con))
  }
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM u")$n, 0L)
})

test_that("a table can be overwritten from a stream of itself", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1:3))
  dbWriteTableArrow(con, "t", dbReadTableArrow(con, "t"), overwrite = TRUE)
  expect_identical(dbReadTable(con, "t"), data.frame(a = 1:3))
  dbWriteTableArrow(
    con,
    "t",
    dbGetQueryArrow(con, "SELECT a * 2 AS b FROM t"),
    overwrite = TRUE
  )
  expect_identical(dbReadTable(con, "t"), data.frame(b = c(2L, 4L, 6L)))
  expect_false(sqliteIsTransacting(con))
})

test_that("the methods leave the random number generator alone", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  withr::local_seed(1)
  expected <- runif(1)
  withr::local_seed(1)
  dbWriteTableArrow(con, "t", data.frame(a = 1L))
  dbAppendTableArrow(con, "t", data.frame(a = 2L))
  expect_identical(runif(1), expected)
})

test_that("a uint64 beyond int64 fails in the fallback as in the Arrow bind", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (d, u)")
  # 2^63 + 4096 in the third row
  u64 <- arrow_int_array(c(1, NA, 2^63 + 4096), nanoarrow::na_uint64(), 8)
  decimal <- nanoarrow::as_nanoarrow_array(
    c(1.5, 2, 3),
    schema = nanoarrow::na_decimal128(10, 2)
  )
  message <- paste(
    "Can't bind parameter 2 in row 3:",
    "the value 9223372036854779904 is beyond the range of a signed 64-bit integer."
  )
  expect_error(
    dbAppendTableArrow(con, "t", arrow_struct(d = decimal, u = u64)),
    message,
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  # The bind path fails alike, without the decimal
  expect_error(
    dbAppendTableArrow(con, "t", arrow_struct(d = u64, u = u64)),
    "Can't bind parameter 1 in row 3: the value 9223372036854779904",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)

  # Rows count across chunks; the largest int64 still fits
  stream <- nanoarrow::basic_array_stream(list(
    arrow_struct(d = decimal, u = arrow_int_array(c(0, 2^63 - 1024, 5), nanoarrow::na_uint64(), 8)),
    arrow_struct(d = decimal, u = arrow_int_array(c(2^64 - 2048, 1, 2), nanoarrow::na_uint64(), 8))
  ))
  expect_error(
    dbAppendTableArrow(con, "t", stream),
    "Can't bind parameter 2 in row 4: the value 18446744073709549568 is beyond",
    fixed = TRUE
  )
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)
  expect_false(sqliteIsTransacting(con))
})

test_that("a failed rollback is attached to the original error, also under warn = 2", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (a INTEGER UNIQUE)")
  local_mocked_bindings(rollback_savepoint = function(...) stop("injected failure"))
  withr::local_options(warn = 2)
  dbBegin(con)
  cnd <- expect_error(
    dbAppendTableArrow(con, "t", data.frame(a = c(1L, 1L))),
    class = "RSQLite_error_constraint"
  )
  expect_match(conditionMessage(cnd), "UNIQUE constraint failed: t.a")
  expect_match(conditionMessage(cnd), "failed too: injected failure")
  expect_identical(conditionMessage(cnd$rollback_error), "injected failure")
  dbRollback(con)
})

test_that("the fallback refuses every uint64 beyond int64, also 2^63, and passes NULLs", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (d, u)")
  decimal <- function(n) {
    nanoarrow::as_nanoarrow_array(rep(1.5, n), schema = nanoarrow::na_decimal128(10, 2))
  }
  max_int64 <- "9223372036854775807"
  cases <- list(
    list(c(2^63), "9223372036854775808", 1),
    list(c(NA, 1, 2^63 + 4096), "9223372036854779904", 3),
    list(c(NA, 2^64 - 1), "18446744073709551615", 2),
    list(c(NA, 2^63 - 1024, NA, 2^63), "9223372036854775808", 4)
  )
  for (case in cases) {
    # 2^64 - 1 and 2^63 - 1 aren't doubles: written from the bits
    values <- case[[1]]
    u64 <- arrow_int_array(values, nanoarrow::na_uint64(), 8)
    if (any(values == 2^64 - 1, na.rm = TRUE)) {
      bytes <- as.raw(u64$buffers[[2]])
      bytes[9:16] <- as.raw(0xff)
      u64 <- nanoarrow::nanoarrow_array_modify(u64, list(buffers = list(u64$buffers[[1]], bytes)))
    }
    expect_error(
      dbAppendTableArrow(con, "t", arrow_struct(d = decimal(length(values)), u = u64)),
      paste0(
        "Can't bind parameter 2 in row ", case[[3]], ": the value ", case[[2]],
        " is beyond the range of a signed 64-bit integer."
      ),
      fixed = TRUE,
      class = "RSQLite_error_error"
    )
  }
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 0L)

  # INT64_MAX and NULLs pass, written from the bits of 2^63 - 1
  u64 <- arrow_int_array(c(NA, 0, 0, NA), nanoarrow::na_uint64(), 8)
  bytes <- as.raw(u64$buffers[[2]])
  bytes[9:16] <- as.raw(c(rep(0xff, 7), 0x7f))
  u64 <- nanoarrow::nanoarrow_array_modify(u64, list(buffers = list(u64$buffers[[1]], bytes)))
  expect_identical(
    dbAppendTableArrow(con, "t", arrow_struct(d = decimal(4), u = u64)),
    4L
  )
  expect_identical(
    dbGetQuery(con, "SELECT CAST(u AS TEXT) AS u FROM t")$u,
    c(NA, max_int64, "0", NA)
  )

  # A slice: only the rows in it count, and the rows number from its start
  dbExecute(con, "DELETE FROM t")
  u64 <- arrow_int_array(c(2^63, 1, 2, 2^63 + 2048), nanoarrow::na_uint64(), 8)
  sliced <- nanoarrow::nanoarrow_array_modify(
    arrow_struct(d = decimal(4), u = u64),
    list(offset = 1, length = 2)
  )
  expect_identical(dbAppendTableArrow(con, "t", sliced), 2L)
  expect_identical(dbGetQuery(con, "SELECT CAST(u AS TEXT) AS u FROM t")$u, c("1", "2"))
  sliced <- nanoarrow::nanoarrow_array_modify(
    arrow_struct(d = decimal(4), u = u64),
    list(offset = 1, length = 3)
  )
  expect_error(
    dbAppendTableArrow(con, "t", sliced),
    "Can't bind parameter 2 in row 3: the value 9223372036854777856 is beyond",
    fixed = TRUE
  )
  expect_identical(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 2L)
})

test_that("a failed rollback shows in the message of an rlang error", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTableArrow(con, "t", data.frame(a = 1L))
  local_mocked_bindings(rollback_savepoint = function(...) stop("injected failure"))
  dbBegin(con)
  cnd <- expect_error(dbWriteTableArrow(con, "t", data.frame(a = 2L)), "exists in database")
  expect_s3_class(cnd, "rlang_error")
  expect_match(conditionMessage(cnd), "failed too: injected failure")
  dbRollback(con)

  # Also with a body that is a function, and for other errors
  cnd <- attach_rollback_error(
    rlang::error_cnd(message = "head", body = function(cnd, ...) c(i = "detail")),
    simpleError("injected"),
    "sp"
  )
  expect_match(conditionMessage(cnd), "head")
  expect_match(conditionMessage(cnd), "detail")
  expect_match(conditionMessage(cnd), "Rolling back savepoint sp failed too: injected")
  cnd <- attach_rollback_error(simpleError("plain"), simpleError("injected"), "sp")
  expect_identical(
    conditionMessage(cnd),
    "plain\nRolling back savepoint sp failed too: injected"
  )
})

test_that("an interrupt during the write rolls back on exit", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbWriteTable(con, "t", data.frame(a = 1L))
  # The body writes a row, then is interrupted
  local_mocked_bindings(insert_arrow_stream = function(conn, ...) {
    dbExecute(conn, "INSERT INTO t VALUES (2)")
    rlang::interrupt()
  })
  out <- tryCatch(
    dbAppendTableArrow(con, "t", data.frame(a = 3L)),
    interrupt = function(cnd) "interrupted"
  )
  expect_identical(out, "interrupted")
  expect_false(sqliteIsTransacting(con))
  expect_identical(dbReadTable(con, "t"), data.frame(a = 1L))
})
