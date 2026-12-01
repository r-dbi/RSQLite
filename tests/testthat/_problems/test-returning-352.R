# Extracted from test-returning.R:352

# setup ------------------------------------------------------------------------
library(testthat)
test_env <- simulate_test_env(package = "RSQLite", path = "..")
attach(test_env, warn.conflicts = FALSE)

# test -------------------------------------------------------------------------
skip_on_cran()
skip_if(getRversion() < "4.0")
skip_unless_callr_loads_tested_rsqlite()
timeout_ms <- 60000
session <- callr::r_session$new(wait_timeout = timeout_ms)
on.exit(session$close(), add = TRUE)
session$run(function() {
    .GlobalEnv$con <- DBI::dbConnect(RSQLite::SQLite(), ":memory:")
    # Only the first two parameter sets return a row,
    # each of the others counts to 100, so that reading ahead takes a minute
    .GlobalEnv$res <- DBI::dbSendQuery(
      .GlobalEnv$con,
      "SELECT ?1 AS x WHERE ?1 <= 2 OR (
         SELECT count(*) FROM (
           WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 100)
           SELECT i FROM c
         )
       ) < 0"
    )
    DBI::dbBind(.GlobalEnv$res, list(seq_len(1e7)))
    NULL
  })
started <- tempfile()
on.exit(unlink(started), add = TRUE)
session$call(
    function(started) {
      tryCatch(
        {
          file.create(started)
          DBI::dbFetch(.GlobalEnv$res, n = 2)
        },
        interrupt = function(e) {
          writeLines("interrupted")
        }
      )
      writeLines("done")
    },
    list(started)
  )
deadline <- Sys.time() + timeout_ms / 1000
while (!file.exists(started) && Sys.time() < deadline) {
    Sys.sleep(0.05)
  }
expect_true(file.exists(started))
expect_equal(session$poll_process(500), "timeout")
expect_equal(session$get_state(), "busy")
expect_true(session$interrupt())
expect_equal(session$poll_process(timeout_ms), "ready")
out <- session$read()
expect_equal(out$code, 200)
expect_equal(gsub("\r", "", out$stdout), "interrupted\ndone\n")
state <- session$run(function() {
    list(
      completed = DBI::dbHasCompleted(.GlobalEnv$res),
      count = DBI::dbGetRowCount(.GlobalEnv$res),
      rows = nrow(DBI::dbFetch(.GlobalEnv$res))
    )
  })
