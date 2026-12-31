# dbColumnInfo() and dbFetch(n = 0) decide the column types from the row that
# the next fetch returns, without reading its values

# The type that dbColumnInfo() reports for a column of a fetched data frame
# with `bigint = "integer64"`
column_info_type <- function(x) {
  if (inherits(x, "Date")) {
    "Date"
  } else if (inherits(x, "POSIXct")) {
    "POSIXct"
  } else if (inherits(x, "hms")) {
    "hms"
  } else {
    typeof(x)
  }
}

# Checks every combination and reports the failed checks by case at once:
# an expectation per combination would take most of the time
test_that("dbColumnInfo() and dbFetch(n = 0) take the types of the first row without warnings", {
  failed <- character()
  for (decl in column_type_decls) {
    for (name in c(names(column_type_values), "empty")) {
      for (extended_types in c(FALSE, TRUE)) {
        bigints <- "integer64"
        if (name == "int64") {
          bigints <- c("integer64", "integer", "numeric", "character")
        }
        for (bigint in bigints) {
          local({
            con <- dbConnect(
              SQLite(),
              ":memory:",
              extended_types = extended_types,
              bigint = bigint,
              check_utf8 = TRUE
            )
            withr::defer(dbDisconnect(con))
            values <- if (name == "empty") character() else column_type_values[[name]]
            res <- local_column_result(con, decl, values)

            col_info <- utf8_with_warnings(dbColumnInfo(res))
            peek <- utf8_with_warnings(dbFetch(res, n = 0))
            rows <- suppressWarnings(dbFetch(res))

            checks <- c(
              info_warns = length(col_info$warnings) > 0,
              peek_warns = length(peek$warnings) > 0,
              peek_rows = nrow(peek$value) != 0,
              rows = nrow(rows) != length(values),
              peek_types = !identical(column_types(peek$value), column_types(rows)),
              info_type = bigint == "integer64" &&
                !identical(col_info$value$type, column_info_type(rows$x))
            )
            if (any(checks)) {
              failed <<- c(
                failed,
                paste(decl, name, extended_types, bigint, names(which(checks)))
              )
            }
          })
        }
      }
    }
  }
  expect_identical(failed, character())
})

test_that("dbColumnInfo() and dbFetch(n = 0) take the types of the next row without warnings", {
  firsts <- column_type_values[c("null", "int", "real", "text", "blob")]
  fetch_rest <- function(decl, values, extended_types, peek) {
    con <- dbConnect(
      SQLite(),
      ":memory:",
      extended_types = extended_types,
      check_utf8 = TRUE
    )
    withr::defer(dbDisconnect(con))
    res <- local_column_result(con, decl, values)
    suppressWarnings(dbFetch(res, n = 1))
    out <- list()
    if (peek) {
      out$col_info <- utf8_with_warnings(dbColumnInfo(res))
      out$peek <- utf8_with_warnings(dbFetch(res, n = 0))
    }
    out$rest <- utf8_with_warnings(dbFetch(res))
    out
  }

  failed <- character()
  for (decl in c("INTEGER", "REAL", "TEXT", "BLOB", "DATE", NA)) {
    for (first in firsts) {
      for (name in names(column_type_values)) {
        all_extended_types <- FALSE
        if (identical(decl, "DATE")) {
          all_extended_types <- c(FALSE, TRUE)
        }
        for (extended_types in all_extended_types) {
          values <- c(first, column_type_values[[name]])
          with_peek <- fetch_rest(decl, values, extended_types, peek = TRUE)
          without_peek <- fetch_rest(decl, values, extended_types, peek = FALSE)
          rest <- with_peek$rest$value

          checks <- c(
            info_warns = length(with_peek$col_info$warnings) > 0,
            peek_warns = length(with_peek$peek$warnings) > 0,
            peek_types = !identical(
              column_types(with_peek$peek$value),
              column_types(rest)
            ),
            info_type = !identical(
              with_peek$col_info$value$type,
              column_info_type(rest$x)
            ),
            # The peek changes nothing for the fetch that returns the row
            rest = !identical(with_peek$rest, without_peek$rest)
          )
          if (any(checks)) {
            failed <- c(
              failed,
              paste(decl, first, name, extended_types, names(which(checks)))
            )
          }
        }
      }
    }
  }
  expect_identical(failed, character())
})

test_that("dbColumnInfo() reports the types of the row the next fetch returns", {
  info_type <- function(decl, values, n = 0, ...) {
    con <- dbConnect(SQLite(), ":memory:", ...)
    withr::defer(dbDisconnect(con))
    res <- local_column_result(con, decl, values)
    if (n > 0) {
      dbFetch(res, n = n)
    }
    dbColumnInfo(res)$type
  }

  # The first row
  expect_identical(info_type("INTEGER", "1"), "integer")
  expect_identical(info_type("INTEGER", "1099511627776"), "double")
  expect_identical(info_type("INTEGER", "'abc'"), "character")
  expect_identical(info_type("INTEGER", "NULL"), "integer")
  expect_identical(info_type("REAL", "1"), "double")
  expect_identical(info_type("TEXT", "1"), "character")
  expect_identical(info_type("TEXT", "X'ff'"), "list")
  expect_identical(info_type("BLOB", "NULL"), "list")
  expect_identical(info_type("", "NULL"), "logical")
  expect_identical(info_type(NA, "NULL"), "logical")
  expect_identical(info_type(NA, "1.5"), "double")
  expect_identical(info_type("DATE", "'2020-01-02'"), "character")
  expect_identical(info_type("DATE", "1"), "integer")

  # No rows
  expect_identical(info_type("INTEGER", character()), "integer")
  expect_identical(info_type("TEXT", character()), "character")
  expect_identical(info_type(NA, character()), "logical")

  # Extended types decide by the declared type,
  # also for values they can't convert
  for (value in c("'2020-01-02'", "'abc'", "X'ff'", "1", "NULL")) {
    expect_identical(info_type("DATE", value, extended_types = TRUE), "Date")
    expect_identical(info_type("DATETIME", value, extended_types = TRUE), "POSIXct")
    expect_identical(info_type("TIME", value, extended_types = TRUE), "hms")
  }
  expect_identical(info_type("DATE", character(), extended_types = TRUE), "Date")

  # After a fetch, integers widen, other types stay
  expect_identical(info_type("INTEGER", c("1", "1.5"), n = 1), "double")
  expect_identical(info_type("INTEGER", c("1", "1099511627776"), n = 1), "double")
  expect_identical(info_type("INTEGER", c("1", "'abc'"), n = 1), "integer")
  expect_identical(info_type("INTEGER", c("NULL", "'abc'"), n = 1), "integer")
  expect_identical(info_type(NA, c("NULL", "'abc'"), n = 1), "character")
  expect_identical(info_type(NA, c("'abc'", "1"), n = 1), "character")
  expect_identical(info_type(NA, c("1.5", "1"), n = 1), "double")
  expect_identical(info_type(NA, c("X'ff'", "1"), n = 1), "list")
})

test_that("dbColumnInfo() and dbFetch(n = 0) raise no warning for a date they can't convert", {
  con <- dbConnect(SQLite(), ":memory:", extended_types = TRUE)
  withr::defer(dbDisconnect(con))
  res <- local_column_result(con, "DATE", c("'oops'", "'2026-01-02'"))

  # No handler of a warning runs while the column info is read
  expect_no_warning(col_info <- dbColumnInfo(res))
  expect_identical(col_info$type, "Date")
  expect_no_warning(out <- dbFetch(res, n = 0))
  expect_s3_class(out$x, "Date")

  # The fetch that returns the row warns about it
  expect_warning(out <- dbFetch(res), "Unknown string format")
  expect_identical(out$x, as.Date(c(NA, "2026-01-02")))
})

test_that("dbFetch() after a peek warns about a blob in a character column", {
  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con))
  res <- local_column_result(con, "TEXT", c("'abc'", "X'6162'"))
  expect_identical(dbFetch(res, n = 1)$x, "abc")

  expect_no_warning(col_info <- dbColumnInfo(res))
  expect_identical(col_info$type, "character")
  expect_no_warning(dbFetch(res, n = 0))

  # The peek reads no value, so the blob is still a blob for the fetch
  expect_warning(
    out <- dbFetch(res),
    "first seen values of type string, coercing other values of type blob",
    fixed = TRUE
  )
  expect_identical(out$x, "ab")
})
