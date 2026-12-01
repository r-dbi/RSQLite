# Checks of the values of Arrow parameters that name the parameter and the row,
# see SqliteArrowParamSource::check_offsets() and bind_parameter()

test_that("offsets of utf8 and binary values outside their data name the parameter and row", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  res <- local_arrow_result(con, "SELECT $x AS x")

  types <- list(
    nanoarrow::na_string(),
    nanoarrow::na_large_string(),
    nanoarrow::na_binary(),
    nanoarrow::na_large_binary()
  )
  data <- charToRaw("abc")
  for (type in types) {
    # Beyond the data, which the last offset gives, then decreasing
    for (offsets in list(c(0, 1, 5, 3), c(0, 2, 1, 3))) {
      params <- arrow_unvalidated_struct(
        x = arrow_offsets_array(type, offsets, data)
      )
      expect_error(
        bind_arrow_stream(res, arrow_unvalidated_stream(params)),
        "Can't bind parameter 1 ($x) in row 2: the offsets of its value point outside the data.",
        fixed = TRUE,
        class = "RSQLite_error_error"
      )
    }
  }

  # Of the value that a dictionary index points to
  values <- arrow_offsets_array(nanoarrow::na_string(), c(0, 1, 5, 3), data)
  params <- arrow_unvalidated_struct(
    x = arrow_dictionary_array(c(0, 1), values, nanoarrow::na_int32(), 4)
  )
  expect_error(
    bind_arrow_stream(res, arrow_unvalidated_stream(params)),
    "Can't bind parameter 1 ($x) in row 2: the offsets of its value point outside the data.",
    fixed = TRUE,
    class = "RSQLite_error_error"
  )

  # A value that no row binds fails with nanoarrow's message,
  # here under a null row of the struct array
  column <- arrow_offsets_array(nanoarrow::na_string(), c(0, 1, 0, 1), data)
  params <- nanoarrow::nanoarrow_array_modify(
    arrow_unvalidated_struct(x = column),
    list(null_count = 1, buffers = list(arrow_validity(c(TRUE, FALSE, TRUE)))),
    validate = FALSE
  )
  expect_error(
    bind_arrow_stream(res, arrow_unvalidated_stream(params)),
    "^Invalid Arrow parameters: ",
    class = "RSQLite_error_error"
  )
})

test_that("values beyond SQLite's length limit fail at their row, before they are read", {
  skip_if_not_installed("nanoarrow")
  con <- local_arrow_con()
  dbExecute(con, "CREATE TABLE t (x)")
  res <- local_arrow_result(con, "INSERT INTO t VALUES ($x)")

  long <- strrep("a", 31)
  columns <- list(
    nanoarrow::as_nanoarrow_array(c("a", long)),
    nanoarrow::as_nanoarrow_array(c("a", long), schema = nanoarrow::na_large_string()),
    nanoarrow::as_nanoarrow_array(blob::blob(charToRaw("a"), charToRaw(long))),
    nanoarrow::as_nanoarrow_array(
      blob::blob(charToRaw("a"), charToRaw(long)),
      schema = nanoarrow::na_large_binary()
    ),
    nanoarrow::as_nanoarrow_array(factor(c("a", long))),
    # Too long before it is checked for a NUL byte or for UTF-8
    arrow_offsets_array(
      nanoarrow::na_string(),
      c(0, 1, 32),
      c(charToRaw("a"), as.raw(0), charToRaw(substr(long, 2, 31)))
    ),
    arrow_offsets_array(
      nanoarrow::na_string(),
      c(0, 1, 32),
      c(charToRaw("a"), as.raw(0xff), charToRaw(substr(long, 2, 31)))
    )
  )
  # The default limit again after this block
  local({
    # SQLite raises a length limit below 30 bytes to 30
    old <- connection_limit_length(con@ptr, 30L)
    withr::defer(connection_limit_length(con@ptr, old))
    for (column in columns) {
      expect_error(
        bind_arrow_stream(res, arrow_unvalidated_stream(arrow_unvalidated_struct(x = column))),
        "Can't bind parameter 1 ($x) in row 2: string or blob too big.",
        fixed = TRUE,
        class = "RSQLite_error_toobig"
      )
      expect_equal(dbGetRowsAffected(res), 1)
    }

    # Within the limit, text with a NUL byte or invalid UTF-8 fails as such
    invalid <- list(
      list(as.raw(0), "the text contains a NUL byte."),
      list(as.raw(0xff), "the text isn't valid UTF-8.")
    )
    for (case in invalid) {
      column <- arrow_offsets_array(
        nanoarrow::na_string(),
        c(0, 1, 31),
        c(charToRaw("a"), case[[1]], charToRaw(substr(long, 2, 30)))
      )
      expect_error(
        bind_arrow_stream(res, arrow_unvalidated_stream(arrow_unvalidated_struct(x = column))),
        paste("Can't bind parameter 1 ($x) in row 2:", case[[2]]),
        fixed = TRUE,
        class = "RSQLite_error_error"
      )
    }
  })

  # At the default limit only large values can exceed it,
  # since src/Makevars sets SQLITE_MAX_LENGTH to 2147483647 bytes.
  # These claim 3e9 bytes over one byte of data:
  # reading them would read out of bounds.
  for (type in list(nanoarrow::na_large_string(), nanoarrow::na_large_binary())) {
    column <- arrow_offsets_array(type, c(0, 3e9), charToRaw("a"))
    expect_error(
      bind_arrow_stream(res, arrow_unvalidated_stream(arrow_unvalidated_struct(x = column))),
      "Can't bind parameter 1 ($x) in row 1: string or blob too big.",
      fixed = TRUE,
      class = "RSQLite_error_toobig"
    )
  }
})
