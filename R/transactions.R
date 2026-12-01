#' @include SQLiteConnection.R
NULL

#' SQLite transaction management
#'
#' By default, SQLite is in auto-commit mode.
#' `dbBegin()` starts a SQLite transaction and turns auto-commit off.
#' `dbCommit()` and `dbRollback()` commit and rollback the transaction, respectively and turn auto-commit on.
#' [DBI::dbWithTransaction()] is a convenient wrapper that makes sure that `dbCommit()` or `dbRollback()` is called.
#' A helper function `sqliteIsTransacting()` is available to check the current transaction status of the connection.
#'
#' @seealso
#' The corresponding generic functions [DBI::dbBegin()], [DBI::dbCommit()],
#' and [DBI::dbRollback()].
#'
#' @param conn a \code{\linkS4class{SQLiteConnection}} object, produced by [DBI::dbConnect()]
#' @param ... Needed for compatibility with generic.
#'   Otherwise ignored.
#' @param name Supply a name to use a named savepoint.
#'   This allows you to nest multiple transaction
#' @param .name For backward compatibility, do not use.
#' @return
#' `dbBegin()`, `dbCommit()`, and `dbRollback()` return `TRUE`, invisibly.
#' `sqliteIsTransacting()` returns a logical scalar.
#' @examples
#' library(DBI)
#' con <- dbConnect(SQLite(), ":memory:")
#' dbWriteTable(con, "arrests", datasets::USArrests)
#' dbGetQuery(con, "select count(*) from arrests")
#'
#' dbBegin(con)
#' rs <- dbSendStatement(con, "DELETE from arrests WHERE Murder > 1")
#' dbGetRowsAffected(rs)
#' dbClearResult(rs)
#'
#' dbGetQuery(con, "select count(*) from arrests")
#'
#' dbRollback(con)
#' dbGetQuery(con, "select count(*) from arrests")[1, ]
#'
#' dbBegin(con)
#' rs <- dbSendStatement(con, "DELETE FROM arrests WHERE Murder > 5")
#' dbClearResult(rs)
#' dbCommit(con)
#' dbGetQuery(con, "SELECT count(*) FROM arrests")[1, ]
#'
#' # Named savepoints can be nested --------------------------------------------
#' dbBegin(con, name = "a")
#' dbBegin(con, name = "b")
#' sqliteIsTransacting(con)
#' dbRollback(con, name = "b")
#' dbCommit(con, name = "a")
#'
#' dbDisconnect(con)
#' @name sqlite-transaction
NULL

compat_name <- function(name, .name) {
  if (!is.null(.name)) {
    warning("Please use `dbBegin(..., name = \"<savepoint>\")` to specify the name of the savepoint.",
      call. = FALSE
    )
    .name
  } else {
    name
  }
}

# A savepoint name that no other call of this process uses,
# numbered rather than random, so that it leaves R's random number generator alone
savepoint_ids <- new.env(parent = emptyenv())
savepoint_ids$n <- 0

get_savepoint_id <- function(name) {
  savepoint_ids$n <- savepoint_ids$n + 1
  paste0(name, "_", Sys.getpid(), "_", sprintf("%.0f", savepoint_ids$n))
}

#' @export
#' @name sqlite-transaction
sqliteIsTransacting <- function(conn) {
  return(connection_in_transaction(conn@ptr))
}

# Rolls back the savepoint `name` of dbWriteTable(), from on.exit().
# A savepoint that started the transaction is rolled back with ROLLBACK,
# which needs no lock and releases those of the connection:
# ROLLBACK TO and RELEASE may need a lock that another connection holds,
# and leave the transaction open when they can't get it.
rollback_savepoint <- function(conn, name, in_transaction) {
  if (in_transaction) {
    dbRollback(conn, name = name)
  } else {
    dbExecute(conn, "ROLLBACK")
  }
}

# Evaluates `code` in the new savepoint of `conn` named after `method`,
# for the methods that write from Arrow streams, and releases it.
# After a failure, also of the release, no savepoint or transaction
# that this call began remains open, see abandon_savepoint(),
# and the error of the failure is raised.
# If the rollback fails too, its error is attached to that error
# as the field `rollback_error` and a line of its message,
# rather than raised as a warning, which `options(warn = 2)` would make
# the error that is raised.
# An interrupt, also between the SAVEPOINT and the code, rolls back on exit.
with_savepoint <- function(conn, method, code) {
  in_transaction <- connection_in_transaction(conn@ptr)
  name <- get_savepoint_id(method)
  pending <- TRUE
  # A failure of this rollback, after an interrupt, can't replace the interrupt
  on.exit(if (pending) abandon_savepoint(conn, name, in_transaction))
  began <- FALSE
  out <- tryCatch(
    {
      dbBegin(conn, name = name)
      began <- TRUE
      out <- code
      dbCommit(conn, name = name)
      out
    },
    error = function(e) {
      pending <<- FALSE
      if (began) {
        failure <- abandon_savepoint(conn, name, in_transaction)
        if (!is.null(failure)) {
          e <- attach_rollback_error(e, failure, name)
        }
      }
      stop(e)
    }
  )
  pending <- FALSE
  out
}

# Rolls back the savepoint `name` after a failure
# with rollback_savepoint(): a savepoint that began the transaction
# with ROLLBACK, which also ends a transaction whose RELEASE failed.
# SQLite may have rolled back the whole transaction itself,
# as for ON CONFLICT ROLLBACK, RAISE(ROLLBACK) or some I/O errors,
# and the savepoint with it: then nothing is left to roll back.
# Returns the error of a failure, or `NULL`.
abandon_savepoint <- function(conn, name, in_transaction) {
  tryCatch(
    {
      if (dbIsValid(conn) && connection_in_transaction(conn@ptr)) {
        rollback_savepoint(conn, name, in_transaction)
      }
      NULL
    },
    error = function(e) e
  )
}

# The error `e` with the error `failure` of the rollback of the savepoint `name`
# as the field `rollback_error` and a line of its message:
# a bullet of the body of an rlang error, which formats its message from it,
# and a line appended to the message of any other error
attach_rollback_error <- function(e, failure, name) {
  e$rollback_error <- failure
  line <- paste0(
    "Rolling back savepoint ", name, " failed too: ", conditionMessage(failure)
  )
  if (!inherits(e, "rlang_error")) {
    e$message <- paste0(conditionMessage(e), "\n", line)
    return(e)
  }
  body <- e$body
  if (is.function(body)) {
    e$body <- function(cnd, ...) c(body(cnd, ...), x = line)
  } else {
    e$body <- c(body, x = line)
  }
  e
}
