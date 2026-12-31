test_that("dbConnect() accepts vfs = 'http'", {
  skip_if_no_http_vfs()

  server <- local_http_server(
    http_test_db(c(
      "CREATE TABLE t(x INTEGER);",
      "INSERT INTO t VALUES (1), (2), (3);"
    )),
    ranges = TRUE
  )

  con <- dbConnect(
    SQLite(),
    paste0("file:", server$url, "?immutable=1"),
    vfs = "http",
    flags = SQLITE_RO
  )
  withr::defer(dbDisconnect(con))

  expect_equal(con@vfs, "http")
  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 3L)
})
