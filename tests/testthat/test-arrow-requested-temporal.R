# Arrow chunks and streams with requested large_utf8, large_binary, date64,
# time, timestamp and duration types, see src/SqliteArrowColumn.h
# and requested_arrow_kinds() in src/result.cpp.

test_that("large_utf8 and large_binary take the values of utf8 and binary", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_values_table(con, c("'abc'", "x'0102'", "1.5", "x'FF'", "NULL", "''"))

  x <- fetch_requested(con, nanoarrow::na_large_string(), c(
    "Column `x`: 2 values of type real or blob converted to large_utf8",
    "Column `x`: 1 value is not valid UTF-8 or contains a NUL byte, NULL is returned"
  ))
  expected <- c("abc", "\001\002", "1.5", NA, NA, "")
  expect_identical(nanoarrow::convert_array(x, character()), expected)
  utf8 <- fetch_requested(con, nanoarrow::na_string(), c(
    "Column `x`: 2 values of type real or blob converted to utf8",
    "Column `x`: 1 value is not valid UTF-8 or contains a NUL byte, NULL is returned"
  ))
  expect_identical(nanoarrow::convert_array(utf8, character()), expected)

  x <- fetch_requested(con, nanoarrow::na_large_binary(), c(
    "Column `x`: 3 values of type real or text converted to large_binary"
  ))
  expect_identical(
    nanoarrow::convert_array(x, blob::blob()),
    blob::as_blob(list(
      charToRaw("abc"), as.raw(1:2), charToRaw("1.5"), as.raw(0xFF), NULL, raw()
    ))
  )
})

test_that("large_utf8 and large_binary have no byte limit", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  write_sized_table(con, c(8, 20, 8))
  sql <- "SELECT s, b FROM t ORDER BY i"

  # utf8 and binary take one value of 8 bytes per chunk of at most 10 bytes,
  # and fail for one of 20
  res <- local_limited_result(con, sql, 10)
  small <- nanoarrow::na_struct(list(
    s = nanoarrow::na_string(),
    b = nanoarrow::na_binary()
  ))
  expect_equal(fetch_arrow_chunk(res, schema = small)$length, 1)
  expect_error(
    fetch_arrow_chunk(res, schema = small),
    "Column `s`: a value of 20 bytes exceeds the limit of 10 bytes"
  )
  dbClearResult(res)

  res <- local_limited_result(con, sql, 10)
  large <- nanoarrow::na_struct(list(
    s = nanoarrow::na_large_string(),
    b = nanoarrow::na_large_binary()
  ))
  chunk <- fetch_arrow_chunk(res, schema = large)
  expect_valid_chunk(chunk)
  expect_equal(arrow_formats(chunk), c(s = "U", b = "Z"))
  values <- nanoarrow::convert_array(chunk)
  expect_identical(nchar(values$s), c(8L, 20L, 8L))
  expect_identical(lengths(values$b), c(8L, 20L, 8L))
  expect_true(dbHasCompleted(res))
})

test_that("date64 takes the days of date32 in milliseconds", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # The largest number of days whose milliseconds int64 holds,
  # beyond the range of date32
  write_values_table(con, c(
    "'2024-01-02'", "'1969-12-31'", "19000", "-1.9",
    "106751991167", "-106751991167", "106751991168", "-106751991168", "1e300",
    "'junk'", "x'00'", "NULL"
  ))
  x <- fetch_requested(con, nanoarrow::na_date64(), c(
    "Column `x`: 3 values of type integer or real out of the range of date64, NULL is returned",
    "Column `x`: 2 values of type text or blob can't be read as date64, NULL is returned"
  ))
  expect_identical(arrow_units(x), c(
    "1704153600000", "-86400000", "1641600000000", "-86400000",
    "9223372036828800000", "-9223372036828800000",
    NA, NA, NA, NA, NA, NA
  ))
})

test_that("times of day take every unit", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # A time with an offset is a time of day in UTC;
  # 24:00:00 and negative times are outside the day,
  # and a real just before midnight stops at the last unit of the day
  write_values_table(con, c(
    "'12:34:56'", "'12:34:56.123456789'", "'23:59:59.9999999'",
    "'01:00:00+02:00'", "'24:00:00'", "'-00:00:01'",
    "45296", "45296.5", "86399.9999996", "-1e-7", "86400",
    "'junk'", "x'00'", "NULL"
  ))
  out_of_range <- "4 values of type integer, real or text out of the range of"
  unparsable <- "2 values of type text or blob can't be read as"

  x <- fetch_requested(con, nanoarrow::na_time32("s"), c(
    "Column `x`: 2 values of type real rounded to the nearest time32[s]",
    "Column `x`: 2 values of type text truncated to time32[s]",
    paste0("Column `x`: ", out_of_range, " time32[s], NULL is returned"),
    paste0("Column `x`: ", unparsable, " time32[s], NULL is returned")
  ))
  # 45296.5 rounds to the even second
  expect_identical(arrow_units(x), c(
    "45296", "45296", "86399", "82800", NA, NA,
    "45296", "45296", "86399", NA, NA, NA, NA, NA
  ))

  x <- fetch_requested(con, nanoarrow::na_time32("ms"), c(
    "Column `x`: 1 value of type real rounded to the nearest time32[ms]",
    "Column `x`: 2 values of type text truncated to time32[ms]",
    paste0("Column `x`: ", out_of_range, " time32[ms], NULL is returned"),
    paste0("Column `x`: ", unparsable, " time32[ms], NULL is returned")
  ))
  expect_identical(arrow_units(x), c(
    "45296000", "45296123", "86399999", "82800000", NA, NA,
    "45296000", "45296500", "86399999", NA, NA, NA, NA, NA
  ))

  # Microseconds and nanoseconds don't count the digits they drop
  x <- fetch_requested(con, nanoarrow::na_time64("us"), c(
    paste0("Column `x`: ", out_of_range, " time64[us], NULL is returned"),
    paste0("Column `x`: ", unparsable, " time64[us], NULL is returned")
  ))
  expect_identical(arrow_units(x), c(
    "45296000000", "45296123456", "86399999999", "82800000000", NA, NA,
    "45296000000", "45296500000", "86399999999", NA, NA, NA, NA, NA
  ))

  # 86399.9999996 holds 86399.99999959999695... seconds
  x <- fetch_requested(con, nanoarrow::na_time64("ns"), c(
    paste0("Column `x`: ", out_of_range, " time64[ns], NULL is returned"),
    paste0("Column `x`: ", unparsable, " time64[ns], NULL is returned")
  ))
  expect_identical(arrow_units(x), c(
    "45296000000000", "45296123456789", "86399999999900", "82800000000000",
    NA, NA, "45296000000000", "45296500000000", "86399999999600",
    NA, NA, NA, NA, NA
  ))
})

test_that("a time with an offset ends at 24:00:00 also in nanoseconds", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  values <- c(
    "'24:00:00+00:00'", "'24:00:00.0000005+00:00'", "'24:00:00.000001+00:00'"
  )
  # As SQLite's time() reads them
  expect_identical(
    dbGetQuery(con, paste0("SELECT time(", values, ") AS t", collapse = " UNION ALL "))$t,
    c("00:00:00", NA, NA)
  )
  write_values_table(con, values)
  for (type in list(
    nanoarrow::na_time64("ns"),
    nanoarrow::na_duration("ns"),
    nanoarrow::na_time32("s")
  )) {
    name <- switch(type$format, ttn = "time64[ns]", tDn = "duration[ns]", tts = "time32[s]")
    x <- fetch_requested(con, type, paste0(
      "Column `x`: 2 values of type text can't be read as ", name,
      ", NULL is returned"
    ))
    expect_identical(arrow_units(x), c("0", NA, NA), info = name)
  }
})

test_that("timestamps take every unit and time zone", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # Text without an offset is UTC, an offset shifts it to UTC;
  # before 1970, the digits that a unit drops leave the second before;
  # reals round halves to even
  write_values_table(con, c(
    "'2020-01-01 12:00:00'", "'2020-01-01 12:00:00+02:00'",
    "'2020-01-01 12:00:00.123456789Z'", "'1969-12-31 23:59:59.5'",
    "1577880000", "1.5", "2.5", "-0.5", "'junk'", "NULL"
  ))
  expected <- list(
    s = c("1577880000", "1577872800", "1577880000", "-1", "1577880000", "2", "2", "0"),
    ms = c(
      "1577880000000", "1577872800000", "1577880000123", "-500",
      "1577880000000", "1500", "2500", "-500"
    ),
    us = c(
      "1577880000000000", "1577872800000000", "1577880000123456", "-500000",
      "1577880000000000", "1500000", "2500000", "-500000"
    ),
    ns = c(
      "1577880000000000000", "1577872800000000000", "1577880000123456789",
      "-500000000", "1577880000000000000", "1500000000", "2500000000",
      "-500000000"
    )
  )
  counted <- list(
    s = c(
      "3 values of type real rounded to the nearest",
      "2 values of type text truncated to"
    ),
    ms = "1 value of type text truncated to",
    us = character(),
    ns = character()
  )

  for (unit in names(expected)) {
    # The time zone is only metadata, also an offset or none
    for (timezone in c("", "UTC", "Europe/Vienna", "+02:00")) {
      name <- paste0(
        "timestamp[", unit, if (nzchar(timezone)) paste0(", ", timezone), "]"
      )
      x <- fetch_requested(
        con,
        nanoarrow::na_timestamp(unit, timezone),
        c(
          if (length(counted[[unit]]) > 0) {
            paste0("Column `x`: ", counted[[unit]], " ", name)
          },
          paste0(
            "Column `x`: 1 value of type text can't be read as ", name,
            ", NULL is returned"
          )
        )
      )
      expect_identical(arrow_units(x), c(expected[[unit]], NA, NA), info = name)
    }
  }
})

test_that("timestamps are NULL beyond the range of int64 in their unit", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # Nanoseconds hold the years 1677 to 2262;
  # the smallest int64 is NA in bit64, and NULL here as for microseconds
  write_values_table(con, c(
    "9223372036", "9223372037", "-9223372036", "-9223372037",
    "'2262-04-11 23:47:16.854775807'", "'2262-04-11 23:47:16.854775808'",
    "'1677-09-21 00:12:43.145224193'", "'1677-09-21 00:12:43.145224192'",
    "9223372036.854775", "1e19"
  ))
  x <- fetch_requested(con, nanoarrow::na_timestamp("ns"), c(
    "Column `x`: 5 values of type integer, real or text out of the range of timestamp[ns], NULL is returned"
  ))
  # 9223372036.854775 holds 9223372036.85477447509765625 seconds
  expect_identical(arrow_units(x), c(
    "9223372036000000000", NA, "-9223372036000000000", NA,
    "9223372036854775807", NA, "-9223372036854775807", NA,
    "9223372036854774475", NA
  ))

  # Seconds hold every integer but the smallest,
  # and the largest double below 2^63, but not 2^63
  con <- local_arrow_con()
  write_values_table(con, c(
    "9223372036854775807", "-9223372036854775807", "-9223372036854775808",
    "9.2233720368547748e18", "9.2233720368547758e18"
  ))
  x <- fetch_requested(con, nanoarrow::na_timestamp("s", "UTC"), c(
    "Column `x`: 2 values of type integer or real out of the range of timestamp[s, UTC], NULL is returned"
  ))
  expect_identical(arrow_units(x), c(
    "9223372036854775807", "-9223372036854775807", NA,
    "9223372036854774784", NA
  ))
})

test_that("durations take every unit, signed and beyond a day", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # A duration with an offset is a time of day in UTC, as dbFetch() reads it;
  # a negative one drops digits toward zero;
  # 0.0005 holds a little more than half a millisecond
  write_values_table(con, c(
    "'12:34:56.5'", "'-01:30:00.25'", "'25:00:00'", "'01:00:00+02:00'",
    "'-00:00:00.0000015'", "90000", "-1.5", "0.0005", "'junk'", "NULL"
  ))
  expected <- list(
    s = c("45296", "-5400", "90000", "82800", "0", "90000", "-2", "0"),
    ms = c("45296500", "-5400250", "90000000", "82800000", "0", "90000000", "-1500", "1"),
    us = c(
      "45296500000", "-5400250000", "90000000000", "82800000000", "-1",
      "90000000000", "-1500000", "500"
    ),
    ns = c(
      "45296500000000", "-5400250000000", "90000000000000", "82800000000000",
      "-1500", "90000000000000", "-1500000000", "500000"
    )
  )
  counted <- list(
    s = c(
      "2 values of type real rounded to the nearest duration[s]",
      "3 values of type text truncated to duration[s]"
    ),
    ms = c(
      "1 value of type real rounded to the nearest duration[ms]",
      "1 value of type text truncated to duration[ms]"
    ),
    us = character(),
    ns = character()
  )
  for (unit in names(expected)) {
    name <- paste0("duration[", unit, "]")
    x <- fetch_requested(con, nanoarrow::na_duration(unit), c(
      if (length(counted[[unit]]) > 0) paste0("Column `x`: ", counted[[unit]]),
      paste0("Column `x`: 1 value of type text can't be read as ", name, ", NULL is returned")
    ))
    expect_identical(arrow_units(x), c(expected[[unit]], NA, NA), info = name)
  }
})

test_that("nanoseconds keep nine digits of text in every form that parses", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  # Fields of one digit, an offset after a space, and a tenth digit
  write_values_table(con, c(
    "'1:2:3.1234567'", "'12:00:00.1234567 +01:00'", "'00:00:00.1234567891'"
  ))
  x <- fetch_requested(con, nanoarrow::na_duration("ns"))
  expect_identical(
    arrow_units(x),
    c("3723123456700", "39600123456700", "123456789")
  )

  con <- local_arrow_con()
  write_values_table(con, c(
    "'2020-1-2 3:4:5.1234567'", "'2020-01-02 03:04:05.1234567891+01:00'"
  ))
  x <- fetch_requested(con, nanoarrow::na_timestamp("ns"))
  expect_identical(
    arrow_units(x),
    c("1577934245123456700", "1577930645123456789")
  )
})

test_that("requested temporal types override the declared types", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con(extended_types = TRUE)
  dbExecute(con, "CREATE TABLE t (d DATE, tm TIME, ts DATETIME)")
  dbExecute(con, "INSERT INTO t VALUES ('2024-01-02', '25:00:00', '2024-01-02 03:04:05.5')")
  res <- local_arrow_result(con, "SELECT d, tm, ts FROM t")
  schema <- nanoarrow::na_struct(list(
    d = nanoarrow::na_date64(),
    tm = nanoarrow::na_duration("s"),
    ts = nanoarrow::na_timestamp("ms", "America/New_York")
  ))
  chunk <- expect_warnings(fetch_arrow_chunk(res, schema = schema))
  expect_valid_chunk(chunk)
  expect_equal(
    arrow_formats(chunk),
    c(d = "tdm", tm = "tDs", ts = "tsm:America/New_York")
  )
  expect_identical(
    vapply(chunk$children, arrow_units, ""),
    c(d = "1704153600000", tm = "90000", ts = "1704164645500")
  )
})

test_that("requested temporal types hold for later chunks, with their unit and zone", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  write_values_table(con, c("NULL", "'2020-01-01 00:00:00.25'", "1.75"))
  res <- local_arrow_result(con, "SELECT x FROM t ORDER BY id")
  vienna_ms <- nanoarrow::na_struct(list(
    x = nanoarrow::na_timestamp("ms", "Europe/Vienna")
  ))

  first <- fetch_arrow_chunk(res, 1, schema = vienna_ms)
  expect_equal(arrow_formats(first), c(x = "tsm:Europe/Vienna"))
  expect_identical(arrow_units(first$children$x), NA_character_)

  # Another time zone or unit is another type
  for (other in list(
    nanoarrow::na_timestamp("ms", "UTC"),
    nanoarrow::na_timestamp("ms"),
    nanoarrow::na_timestamp("us", "Europe/Vienna")
  )) {
    expect_error(
      fetch_arrow_chunk(res, 1, schema = nanoarrow::na_struct(list(x = other))),
      "Can't request other Arrow types than those that the first chunk of this execution has fixed, as for column 1 (`x`).",
      fixed = TRUE
    )
  }

  second <- fetch_arrow_chunk(res, 1, schema = vienna_ms)
  third <- fetch_arrow_chunk(res, 1)
  expect_equal(arrow_formats(second), c(x = "tsm:Europe/Vienna"))
  expect_equal(arrow_formats(third), c(x = "tsm:Europe/Vienna"))
  expect_identical(arrow_units(second$children$x), "1577836800250")
  expect_identical(arrow_units(third$children$x), "1750")
})

test_that("a stream read on another thread builds requested temporal types", {
  skip_if_not_installed("nanoarrow")
  skip_if_not_installed("bit64")
  con <- local_arrow_con()
  write_values_table(con, c(
    "'2020-01-01 12:00:00.123456789'", "1.0005", "x'00'", "NULL"
  ))
  res <- local_arrow_result(con, "SELECT x, x AS y, x AS z FROM t ORDER BY id")
  schema <- nanoarrow::na_struct(list(
    x = nanoarrow::na_timestamp("ns", "UTC"),
    y = nanoarrow::na_duration("ms"),
    z = nanoarrow::na_large_string()
  ))
  stream <- read_arrow_stream(res, 2, schema = schema)

  # The warnings come on R's main thread, at its next call on the result
  out <- expect_warnings(stream_on_thread(stream, "read"))
  expect_identical(out$code, 0L)
  expect_identical(
    schema_formats(out$schema),
    c(x = "tsn:UTC", y = "tDm", z = "U")
  )
  expect_length(out$chunks, 2)
  # 1.0005 holds a little less than 1.0005 seconds
  expect_identical(
    unlist(lapply(out$chunks, function(chunk) arrow_units(chunk$children$x))),
    c("1577880000123456789", "1000500000", NA, NA)
  )
  expect_identical(
    unlist(lapply(out$chunks, function(chunk) arrow_units(chunk$children$y))),
    c(NA, "1000", NA, NA)
  )
  expect_identical(
    unlist(lapply(out$chunks, function(chunk) {
      nanoarrow::convert_array(chunk$children$z, character())
    })),
    c("2020-01-01 12:00:00.123456789", "1.0005", NA, NA)
  )
  expect_warnings(dbHasCompleted(res), c(
    "Column `y`: 1 value of type real rounded to the nearest duration[ms]",
    "Column `y`: 1 value of type text can't be read as duration[ms], NULL is returned",
    "Column `z`: 1 value of type real converted to large_utf8",
    "Column `x`: 1 value of type blob can't be read as timestamp[ns, UTC], NULL is returned",
    "Column `y`: 1 value of type blob can't be read as duration[ms], NULL is returned",
    "Column `z`: 1 value is not valid UTF-8 or contains a NUL byte, NULL is returned"
  ))
  stream$release()
})
