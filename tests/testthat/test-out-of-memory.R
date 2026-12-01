# A heap limit of 16 MB above what SQLite uses lets the step succeed,
# but not the conversion of the large value to UTF-8.
# Those sizes depend on how SQLite allocates, so CRAN skips these tests.

test_that("dbFetch() raises out of memory for a text value it cannot convert", {
  skip_on_cran()

  for (check_utf8 in c(FALSE, TRUE)) {
    local({
      con <- local_utf16_large_text_con(check_utf8 = check_utf8)
      local_sqlite_heap_limit(16e6)

      expect_error(
        dbGetQuery(con, "SELECT id, s FROM t"),
        "Cannot read column 2: out of memory",
        fixed = TRUE,
        info = paste("check_utf8 =", check_utf8)
      )
    })
  }
})

test_that("dbFetch() raises out of memory for a date or time it cannot convert", {
  skip_on_cran()

  con <- local_utf16_large_text_con(extended_types = TRUE)
  dbExecute(con, "CREATE TABLE u (id INTEGER, tm TIME, dttm DATETIME)")
  # The first row parses, so the large value in the second row is the only failure
  dbExecute(con, "INSERT INTO u VALUES (1, '12:34:56', '2026-01-02 12:34:56')")
  dbExecute(con, "INSERT INTO u SELECT id, d, d FROM t WHERE id = 2")

  for (sql in c(
    "SELECT id, d FROM t",
    "SELECT id, tm FROM u",
    "SELECT id, dttm FROM u"
  )) {
    local({
      local_sqlite_heap_limit(16e6)

      # The large value raises the error, not a warning for a failed parse
      expect_no_warning(expect_error(
        dbGetQuery(con, sql),
        "Cannot read column 2: out of memory",
        fixed = TRUE,
        info = sql
      ))
    })
  }
})

test_that("a fetch that runs out of memory completes the result", {
  skip_on_cran()

  for (check_utf8 in c(FALSE, TRUE)) {
    local({
      con <- local_utf16_large_text_con(check_utf8 = check_utf8)
      res <- dbSendQuery(con, "SELECT id, s FROM t")
      on.exit(dbClearResult(res), add = TRUE, after = FALSE)
      expect_identical(dbFetch(res, n = 1)$id, 1L)

      local({
        local_sqlite_heap_limit(16e6)
        expect_error(
          dbFetch(res, n = 1),
          "Cannot read column 2: out of memory",
          fixed = TRUE,
          info = paste("check_utf8 =", check_utf8)
        )
      })

      # The row is lost with the error, and the statement is not stepped again
      expect_true(dbHasCompleted(res), info = paste("check_utf8 =", check_utf8))
      expect_identical(dbGetRowCount(res), 1L)
      out <- expect_no_error(dbFetch(res, n = 1))
      expect_identical(nrow(out), 0L)
      expect_named(out, c("id", "s"))
      expect_identical(dbGetRowCount(res), 1L)
    })
  }
})

test_that("a fetch that R cannot allocate for completes the result", {
  skip_on_cran()
  # mem.maxVSize() exists from R 3.6.0
  skip_if(getRversion() < "3.6.0")

  # R may grow its vector heap by 20 MB, the blob needs 40 MB more than that.
  # With much free space, the blob would take too much memory.
  vcells <- gc()[2, ]
  free_mb <- vcells[[4]] - vcells[[2]]
  skip_if(free_mb > 200, "R's vector heap has too much free space")
  blob_size <- round((free_mb + 60) * 2^20)

  con <- dbConnect(SQLite(), ":memory:")
  withr::defer(dbDisconnect(con))
  dbExecute(con, "CREATE TABLE t (id INTEGER, b BLOB)")
  dbExecute(
    con,
    "INSERT INTO t VALUES (1, x'01'), (2, zeroblob(?)), (3, x'03')",
    params = list(blob_size)
  )
  res <- dbSendQuery(con, "SELECT id, b FROM t")
  withr::defer(dbClearResult(res))
  expect_identical(dbFetch(res, n = 1)$id, 1L)

  # R's allocation of the blob fails with an R error,
  # not with an error from SQLite or RSQLite
  local({
    prior <- mem.maxVSize()
    withr::defer(mem.maxVSize(prior))
    mem.maxVSize(gc()[2, 4] + 20)
    # R 4.4.0 says "vector memory limit ... reached",
    # older versions say "vector memory exhausted (limit reached?)"
    expect_error(dbFetch(res, n = 2), "vector memory")
  })

  expect_true(dbHasCompleted(res))
  expect_identical(dbGetRowCount(res), 1L)
  out <- dbFetch(res, n = 1)
  expect_identical(nrow(out), 0L)
  expect_named(out, c("id", "b"))
})

test_that("a fetch of zero rows reads no value, so it doesn't run out of memory", {
  skip_on_cran()

  for (check_utf8 in c(FALSE, TRUE)) {
    local({
      con <- dbConnect(SQLite(), ":memory:", check_utf8 = check_utf8)
      on.exit(dbDisconnect(con))
      dbExecute(con, "PRAGMA encoding = 'UTF-16le'")
      dbExecute(con, "CREATE TABLE t (b TEXT, s TEXT)")
      dbExecute(
        con,
        "INSERT INTO t VALUES ('a', 'a'), (X'', ?)",
        params = list(strrep("x", 4e6))
      )
      res <- dbSendQuery(con, "SELECT b, s FROM t")
      on.exit(dbClearResult(res), add = TRUE, after = FALSE)
      expect_identical(dbFetch(res, n = 1)$b, "a")

      # A fetch of zero rows and the column info look at the types of the next
      # row without converting its values, which needs no memory for them
      local({
        local_sqlite_heap_limit(16e6)
        out <- expect_no_warning(dbFetch(res, n = 0))
        expect_identical(nrow(out), 0L)
        expect_named(out, c("b", "s"))
        expect_identical(
          expect_no_warning(dbColumnInfo(res))$type,
          c("character", "character")
        )
      })
      expect_false(dbHasCompleted(res))

      # The next fetch reads the row, the empty blob as an empty string
      expect_warning(
        out <- dbFetch(res, n = 1),
        "coercing other values of type blob",
        fixed = TRUE
      )
      expect_identical(out$b, "", info = paste("check_utf8 =", check_utf8))
      expect_identical(
        nchar(out$s),
        4000000L,
        info = paste("check_utf8 =", check_utf8)
      )
      expect_true(dbHasCompleted(res))
      expect_identical(dbGetRowCount(res), 2L)
    })
  }
})

test_that("the large text value reads in full without a heap limit", {
  con <- local_utf16_large_text_con(check_utf8 = TRUE)

  out <- dbGetQuery(con, "SELECT id, s FROM t")
  expect_identical(nchar(out$s), c(1L, 4000000L))
})

test_that("empty text and blobs read as empty strings in UTF-16 databases", {
  for (check_utf8 in c(FALSE, TRUE)) {
    local({
      con <- dbConnect(SQLite(), ":memory:", check_utf8 = check_utf8)
      on.exit(dbDisconnect(con))
      dbExecute(con, "PRAGMA encoding = 'UTF-16le'")
      dbExecute(con, "CREATE TABLE t (x TEXT)")
      dbExecute(con, "INSERT INTO t VALUES (''), (X''), (zeroblob(0)), ('a')")

      # The blobs raise the warning for a column of mixed types
      out <- suppressWarnings(dbGetQuery(con, "SELECT x FROM t"))
      expect_identical(
        out$x,
        c("", "", "", "a"),
        info = paste("check_utf8 =", check_utf8)
      )
    })
  }
})
