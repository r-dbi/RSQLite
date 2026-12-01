# Extracted from test-fetch-error.R:374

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
    .GlobalEnv$res <- DBI::dbSendQuery(
      .GlobalEnv$con,
      "WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s)
       SELECT x FROM s LIMIT 50000000"
    )
    NULL
  })
started <- tempfile()
on.exit(unlink(started), add = TRUE)
session$call(
    function(started) {
      tryCatch(
        {
          file.create(started)
          DBI::dbFetch(.GlobalEnv$res, n = -1)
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
expect_equal(session$get_state(), "idle")
state <- session$run(function() {
    list(
      completed = DBI::dbHasCompleted(.GlobalEnv$res),
      count = DBI::dbGetRowCount(.GlobalEnv$res),
      rows = nrow(DBI::dbFetch(.GlobalEnv$res))
    )
  })
expect_true(state$completed)
expect_equal(state$count, 0L)
