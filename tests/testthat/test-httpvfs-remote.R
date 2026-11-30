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

test_that("sqliteRemote() sends the query string of the URL", {
  skip_if_no_http_vfs()

  # Like a presigned URL, with an escaped character in the query string.
  query <- "?X-Amz-Credential=a%2Fb&X-Amz-Signature=c"
  server <- local_http_handler(
    # Runs in another process, so it repeats the query string.
    function(req, body) {
      if (
        !identical(
          req$QUERY_STRING,
          "?X-Amz-Credential=a%2Fb&X-Amz-Signature=c"
        )
      ) {
        return(list(status = 403L, headers = list(), body = "bad signature"))
      }
      list(status = 200L, headers = list(), body = body)
    },
    http_test_db(c(
      "CREATE TABLE t(x INTEGER);",
      "INSERT INTO t VALUES (1), (2), (3);"
    ))
  )

  # The fragment is not sent.
  con <- sqliteRemote(paste0(server$url, query, "#fragment"))
  withr::defer(dbDisconnect(con))

  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 3L)
  expect_match(
    server$requests(),
    "/db.sqlite?X-Amz-Credential=a%2Fb&X-Amz-Signature=c",
    fixed = TRUE
  )
})

test_that("http VFS reads a database from a server that rejects HEAD", {
  skip_if_no_http_vfs()

  # A presigned URL for GET is not valid for HEAD,
  # so the size must come from the ranged GET responses.
  server <- local_http_handler(
    function(req, body) {
      if (req$REQUEST_METHOD == "HEAD") {
        return(list(status = 403L, headers = list(), body = raw()))
      }
      m <- regmatches(
        req$HTTP_RANGE,
        regexec("^bytes=([0-9]+)-([0-9]+)$", req$HTTP_RANGE)
      )[[1]]
      from <- as.numeric(m[[2]])
      to <- min(as.numeric(m[[3]]), length(body) - 1)
      list(
        status = 206L,
        headers = list(
          "Content-Range" = sprintf(
            "bytes %.0f-%.0f/%d",
            from,
            to,
            length(body)
          )
        ),
        body = body[seq(from + 1, to + 1)]
      )
    },
    http_test_db(c(
      "CREATE TABLE t(x INTEGER);",
      "INSERT INTO t VALUES (1), (2), (3);"
    ))
  )

  con <- sqliteRemote(server$url)
  withr::defer(dbDisconnect(con))

  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 3L)
})

test_that("http VFS reads a database from a server that rejects HEAD and ignores Range", {
  skip_if_no_http_vfs()

  server <- local_http_handler(
    function(req, body) {
      if (req$REQUEST_METHOD == "HEAD") {
        return(list(status = 403L, headers = list(), body = raw()))
      }
      list(status = 200L, headers = list(), body = body)
    },
    http_test_db(c(
      "CREATE TABLE t(x INTEGER);",
      "INSERT INTO t VALUES (1), (2), (3);"
    ))
  )

  con <- sqliteRemote(server$url)
  withr::defer(dbDisconnect(con))

  expect_equal(dbGetQuery(con, "SELECT count(*) AS n FROM t")$n, 3L)
})

test_that("http VFS opens an empty file as an empty database", {
  skip_if_no_http_vfs()

  # This used to crash R.
  server <- local_http_server(raw(), ranges = FALSE)

  con <- sqliteRemote(server$url)
  withr::defer(dbDisconnect(con))

  expect_equal(dbListTables(con), character())
})

test_that("sqliteRemote() accepts a URL longer than 1024 characters", {
  skip_if_no_http_vfs()

  server <- local_http_server(
    http_test_db("CREATE TABLE t(x INTEGER);"),
    ranges = TRUE
  )

  con <- sqliteRemote(paste0(server$url, "?pad=", strrep("a", 2000)))
  withr::defer(dbDisconnect(con))

  expect_equal(dbListTables(con), "t")
})
