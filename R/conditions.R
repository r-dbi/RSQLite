#' RSQLite error conditions
#'
#' @description
#' When SQLite reports an error,
#' RSQLite raises an [rlang::abort()] condition
#' that carries SQLite's result code.
#' The class vector of the condition is
#' `c("RSQLite_error_<name>", "RSQLite_error", "rlang_error", "error", "condition")`,
#' where `<name>` is the name of the primary result code in lowercase,
#' such as `constraint` for `SQLITE_CONSTRAINT` or `busy` for `SQLITE_BUSY`.
#' Handlers can dispatch on a specific code or on all SQLite errors.
#' Branch on the code rather than on the message,
#' which may change between versions of SQLite.
#'
#' @details
#' These errors are raised when SQLite fails to prepare a statement,
#' fails to bind a parameter,
#' or fails to run a statement or to read its next row.
#' The message is SQLite's own message, as returned by `sqlite3_errmsg()`;
#' for a parameter that fails to bind,
#' it names the parameter and the row of the parameters.
#' A parameter of a type that RSQLite cannot bind raises an error with the
#' code `SQLITE_ERROR`.
#' An error that SQLite reports while reading ahead past the rows of a fetch
#' is raised by the next fetch, with the same code.
#'
#' The error names the DBI method that ran into it,
#' [DBI::dbSendQuery()], [DBI::dbBind()] or [DBI::dbFetch()].
#' That can be a method DBI calls internally:
#' an error in [DBI::dbGetQuery()] or [DBI::dbExecute()] names `dbSendQuery()`,
#' or `dbBind()` when `params` are given.
#'
#' # Fields
#'
#' The following fields are attached to the condition object:
#'
#' - `code`: SQLite's primary result code, an integer such as `19L`.
#' - `extended_code`: SQLite's extended result code, an integer such as `2067L`
#'   for `SQLITE_CONSTRAINT_UNIQUE`.
#'   It equals `code` when SQLite has no extended code for the error.
#' - `code_name`: the name of the primary result code, such as `"SQLITE_CONSTRAINT"`.
#'
#' See <https://www.sqlite.org/rescode.html> for the codes.
#'
#' # Other errors
#'
#' Errors raised by [DBI::dbConnect()], by [sqliteCopyDatabase()], by loading extensions,
#' by using a connection after [DBI::dbDisconnect()] or a result after [DBI::dbClearResult()],
#' by using a result from a handler while one of its fetches or binds runs,
#' by converting the values of a row,
#' and by checks of the arguments in R or C++
#' are ordinary errors without these classes and fields.
#'
#' @examples
#' con <- dbConnect(SQLite())
#' dbExecute(con, "CREATE TABLE t (a INTEGER PRIMARY KEY)")
#' dbExecute(con, "INSERT INTO t VALUES (1)")
#'
#' # Dispatch on a specific result code
#' tryCatch(
#'   dbExecute(con, "INSERT INTO t VALUES (1)"),
#'   RSQLite_error_constraint = function(e) "already there"
#' )
#'
#' # Read the result codes programmatically
#' cnd <- tryCatch(
#'   dbExecute(con, "INSERT INTO t VALUES (1)"),
#'   RSQLite_error = identity
#' )
#' cnd$code
#' cnd$extended_code
#' cnd$code_name
#'
#' dbDisconnect(con)
#' @name RSQLite-conditions
NULL

# Builds a classed rlang error carrying SQLite's result codes and signals it.
# Called from C++ by `with_sqlite_errors()` at the entry points, see `src/SqliteError.h`.
# `message` is SQLite's message, kept as it is.
# `extended_code` is SQLite's extended result code;
# its low byte is the primary result code.
#
# cpp11 evaluates this helper in the global environment,
# so it runs detached from the caller's frames and cannot find the user-facing call.
# The error is therefore raised with `call = NULL`,
# and `rethrow()` around the C++ entry points fills in the call.
signal_sqlite_error <- function(message, extended_code) {
  extended_code <- as.integer(extended_code)
  code <- bitwAnd(extended_code, 255L)
  name <- sqlite_code_names[code + 1L]
  if (is.na(name)) {
    # A code that this version of RSQLite doesn't know yet
    name <- NULL
  }

  # rlang::abort() appends "rlang_error", "error", and "condition" itself.
  classes <- c(
    if (!is.null(name)) paste0("RSQLite_error_", tolower(name)),
    "RSQLite_error"
  )

  rlang::abort(
    message,
    class = classes,
    call = NULL,
    code = code,
    extended_code = extended_code,
    code_name = if (!is.null(name)) paste0("SQLITE_", name)
  )
}

# The primary result codes from 0 (SQLITE_OK) to 28 (SQLITE_WARNING),
# without the SQLITE_ prefix, from sqlite3.h.
sqlite_code_names <- c(
  "OK",
  "ERROR",
  "INTERNAL",
  "PERM",
  "ABORT",
  "BUSY",
  "LOCKED",
  "NOMEM",
  "READONLY",
  "INTERRUPT",
  "IOERR",
  "CORRUPT",
  "NOTFOUND",
  "FULL",
  "CANTOPEN",
  "PROTOCOL",
  "EMPTY",
  "SCHEMA",
  "TOOBIG",
  "CONSTRAINT",
  "MISMATCH",
  "MISUSE",
  "NOLFS",
  "AUTH",
  "FORMAT",
  "RANGE",
  "NOTADB",
  "NOTICE",
  "WARNING"
)

# Restores the user-facing call on errors raised from C++.
#
# SQLite errors are signaled by `signal_sqlite_error()`,
# which `with_sqlite_errors()` calls through a `cpp11::function`.
# cpp11 evaluates that call in the global environment,
# so the condition is created detached from the frames of the DBI verb and its `call` is empty.
#
# The condition survives the trip back through C++ because R finds its handlers when it is signaled,
# while the C++ frames are still on the stack:
# the calling handler installed here runs first, before anything unwinds.
# It sets the call and signals the same condition again with `stop()`,
# which jumps to the user's handler or to the top level.
# cpp11's unwind protection intercepts that jump at the C++ frames,
# runs their destructors, and resumes it past the `.Call()` boundary.
# The class, the fields and the backtrace captured by `rlang::abort()` stay as they were;
# only the `call` changes.
#
# `rethrow()` wraps the cpp11 entry points that can raise an `RSQLite_error`.
# Base `withCallingHandlers()` rather than `rlang::try_fetch()`,
# because it runs on every `dbFetch()` and costs less.
rethrow <- function(expr, call = dbi_call(parent.frame())) {
  withCallingHandlers(
    expr,
    RSQLite_error = function(cnd) {
      cnd$call <- call
      stop(cnd)
    }
  )
}

# The call that invoked the frame `env`, normally a DBI method.
# S4 wraps a method that has extra formals, such as `dbFetch()`'s `row.names`,
# in a `.local()` closure; the call above that one is the DBI verb.
dbi_call <- function(env) {
  i <- which(vapply(sys.frames(), identical, logical(1), env))
  if (length(i) == 0L) {
    return(NULL)
  }
  i <- max(i)
  call <- sys.call(i)
  if (is.call(call) && identical(call[[1L]], quote(.local))) {
    call <- sys.call(sys.parents()[[i]])
  }
  call
}
