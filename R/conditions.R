#' RSQLite error conditions
#'
#' @description
#' When SQLite reports an error,
#' RSQLite raises an error condition that carries SQLite's result code.
#' It is created with [rlang::error_cnd()] and has no backtrace,
#' so that handling it costs little.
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
#' They are also raised when SQLite fails to open the database in [DBI::dbConnect()],
#' to copy it in [sqliteCopyDatabase()],
#' or to load an extension in [initExtension()] or with `dbConnect(default.extensions = TRUE)`.
#' The message is SQLite's own message, as returned by `sqlite3_errmsg()`;
#' for a parameter that fails to bind,
#' it names the parameter and the row of the parameters.
#' For an error of a fetch that read rows before the error,
#' a line that points to the `rows` field follows SQLite's message,
#' see below.
#' For the errors of opening, copying and loading,
#' SQLite's message follows a description of the step, such as `"Could not connect to database:"`.
#' A parameter of a type that RSQLite cannot bind raises an error with the
#' code `SQLITE_ERROR`.
#' An error that SQLite reports while reading ahead past the rows of a fetch
#' is raised by the next fetch, with the same code.
#'
#' The error names the DBI method or the RSQLite function that ran into it,
#' such as [DBI::dbSendQuery()], [DBI::dbBind()], [DBI::dbFetch()], [DBI::dbConnect()],
#' [sqliteCopyDatabase()] or [initExtension()].
#' That can be a method DBI calls internally.
#' An error in [DBI::dbGetQuery()] names `dbSendQuery()`
#' when SQLite fails to prepare the statement or to read its first row,
#' `dbBind()` instead for the first row when `params` are given,
#' and `dbFetch()` for a later row.
#' An error in [DBI::dbExecute()] names `dbSendStatement()`,
#' or `dbBind()` when `params` are given.
#' An error in [DBI::dbGetQueryArrow()] names `dbSendQueryArrow()`,
#' or `dbBind()` or `dbBindArrow()` when `params` are given.
#' An error of [DBI::dbFetchArrowChunk()] has no `rows` field.
#' An error while an Arrow stream reads is raised by the consumer of the stream,
#' without these classes and fields, see [SQLiteResultArrow-class].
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
#' - `extended_code_name`: the name of the extended result code, such as `"SQLITE_CONSTRAINT_UNIQUE"`.
#'   It equals `code_name` when SQLite has no extended code for the error.
#'
#' - `rows`: only for an error of [DBI::dbFetch()], also through [DBI::dbGetQuery()]:
#'   a data frame with the rows that the fetch read before the error,
#'   with the columns and the row names that the fetch would have returned.
#'   Row names that can't be set leave the rows as they were read.
#'   Building the rows raises no warnings, such as the one about a column of mixed types,
#'   so that a warning doesn't replace the error.
#'   It has zero rows for an error raised before the fetch read a row,
#'   such as the error of the step past the last row of the previous fetch.
#'   These rows count in [DBI::dbGetRowCount()].
#'
#' A name is `NA` for a code that this version of RSQLite doesn't know;
#' an unknown primary result code also gets no `RSQLite_error_<name>` subclass.
#'
#' An SQLite error in [DBI::dbFetch()] ends the result:
#' [DBI::dbHasCompleted()] returns `TRUE`,
#' and later fetches return zero rows.
#' The rows after the error can't be read.
#'
#' See <https://www.sqlite.org/rescode.html> for the codes.
#'
#' # Other errors
#'
#' Errors raised by using a connection after [DBI::dbDisconnect()] or a result after [DBI::dbClearResult()],
#' by using a result from a handler while one of its fetches or binds runs,
#' by converting the values of a row,
#' and by checks of the arguments in R or C++
#' are ordinary errors without these classes and fields.
#' Such an error in [DBI::dbFetch()], or an interrupt, also ends the result,
#' and the rows that the fetch read before it are lost.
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
#' cnd$extended_code_name
#'
#' # Recover the rows that a fetch read before an error
#' dbWriteTable(con, "j", data.frame(v = c("[1]", "[2]", "oops", "[4]")))
#' res <- dbSendQuery(con, "SELECT json(v) AS v FROM j")
#' cnd <- tryCatch(dbFetch(res), RSQLite_error = identity)
#' conditionMessage(cnd)
#' cnd$rows
#' dbHasCompleted(res)
#' dbClearResult(res)
#'
#' dbDisconnect(con)
#' @name RSQLite-conditions
NULL

# Builds a classed rlang error carrying SQLite's result codes and signals it.
# Called from C++ by `with_sqlite_errors()` at the entry points, see `src/SqliteError.h`,
# and for an error of a fetch by `check_fetch_error()`.
# `message` is SQLite's message, kept as it is.
# `extended_code` is SQLite's extended result code;
# its low byte is the primary result code.
# `rows` is the data frame of the rows that a fetch read before the error,
# or `NULL` for an error that is not one of a fetch, which then has no `rows` field.
# If the fetch read rows, the message gets a line that points to them;
# the `message` field stays SQLite's message.
#
# cpp11 evaluates this helper in the global environment,
# so it runs detached from the caller's frames and cannot find the user-facing call.
# The error is therefore raised with `call = NULL`,
# and `rethrow()` around the C++ entry points fills in the call.
# `stop()` with a condition from `rlang::error_cnd()` rather than `rlang::abort()`,
# which would capture a backtrace on every error:
# it costs about a millisecond, and from this detached frame it shows nothing useful.
signal_sqlite_error <- function(message, extended_code, rows = NULL) {
  extended_code <- as.integer(extended_code)
  code <- bitwAnd(extended_code, 255L)
  name <- sqlite_code_names[code + 1L]
  code_name <- if (is.na(name)) NA_character_ else paste0("SQLITE_", name)

  if (extended_code == code) {
    extended_name <- code_name
  } else {
    extended_name <- names(sqlite_extended_codes)[match(extended_code, sqlite_extended_codes)]
  }

  # rlang::error_cnd() appends "rlang_error", "error", and "condition" itself;
  # a code that this version of RSQLite doesn't know yet gets no subclass.
  classes <- c(
    if (!is.na(name)) paste0("RSQLite_error_", tolower(name)),
    "RSQLite_error"
  )

  cnd <- rlang::error_cnd(
    classes,
    message = message,
    call = NULL,
    code = code,
    extended_code = extended_code,
    code_name = code_name,
    extended_code_name = extended_name
  )
  if (!is.null(rows)) {
    cnd$rows <- rows
    n <- nrow(rows)
    if (n > 0L) {
      cnd$body <- rlang::format_error_bullets(c(i = paste0(
        n,
        if (n == 1L) " row" else " rows",
        " read before the error ",
        if (n == 1L) "is" else "are",
        " in the condition's `rows` field."
      )))
    }
  }
  stop(cnd)
}

# `result_fetch()` returns the SQLite error of a fetch
# as a list of class `"RSQLite_fetch_error"` instead of raising it,
# with the rows that the fetch read before the error, see `src/result.cpp`.
# This raises it from R, after the C++ frames have returned,
# so that cpp11 doesn't keep a reference to the condition and its rows.
check_fetch_error <- function(ret) {
  if (inherits(ret, "RSQLite_fetch_error")) {
    signal_sqlite_error(ret$message, ret$extended_code, ret$rows)
  }
  ret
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

# The extended result codes, from sqlite3.h,
# as the primary result code plus a number shifted left by eight bits.
# SQLite has no function that returns the name of an extended code.
sqlite_extended_codes <- c(
  SQLITE_ERROR_MISSING_COLLSEQ = 1L + 1L * 256L,
  SQLITE_ERROR_RETRY = 1L + 2L * 256L,
  SQLITE_ERROR_SNAPSHOT = 1L + 3L * 256L,
  SQLITE_ERROR_RESERVESIZE = 1L + 4L * 256L,
  SQLITE_ERROR_KEY = 1L + 5L * 256L,
  SQLITE_ERROR_UNABLE = 1L + 6L * 256L,
  SQLITE_IOERR_READ = 10L + 1L * 256L,
  SQLITE_IOERR_SHORT_READ = 10L + 2L * 256L,
  SQLITE_IOERR_WRITE = 10L + 3L * 256L,
  SQLITE_IOERR_FSYNC = 10L + 4L * 256L,
  SQLITE_IOERR_DIR_FSYNC = 10L + 5L * 256L,
  SQLITE_IOERR_TRUNCATE = 10L + 6L * 256L,
  SQLITE_IOERR_FSTAT = 10L + 7L * 256L,
  SQLITE_IOERR_UNLOCK = 10L + 8L * 256L,
  SQLITE_IOERR_RDLOCK = 10L + 9L * 256L,
  SQLITE_IOERR_DELETE = 10L + 10L * 256L,
  SQLITE_IOERR_BLOCKED = 10L + 11L * 256L,
  SQLITE_IOERR_NOMEM = 10L + 12L * 256L,
  SQLITE_IOERR_ACCESS = 10L + 13L * 256L,
  SQLITE_IOERR_CHECKRESERVEDLOCK = 10L + 14L * 256L,
  SQLITE_IOERR_LOCK = 10L + 15L * 256L,
  SQLITE_IOERR_CLOSE = 10L + 16L * 256L,
  SQLITE_IOERR_DIR_CLOSE = 10L + 17L * 256L,
  SQLITE_IOERR_SHMOPEN = 10L + 18L * 256L,
  SQLITE_IOERR_SHMSIZE = 10L + 19L * 256L,
  SQLITE_IOERR_SHMLOCK = 10L + 20L * 256L,
  SQLITE_IOERR_SHMMAP = 10L + 21L * 256L,
  SQLITE_IOERR_SEEK = 10L + 22L * 256L,
  SQLITE_IOERR_DELETE_NOENT = 10L + 23L * 256L,
  SQLITE_IOERR_MMAP = 10L + 24L * 256L,
  SQLITE_IOERR_GETTEMPPATH = 10L + 25L * 256L,
  SQLITE_IOERR_CONVPATH = 10L + 26L * 256L,
  SQLITE_IOERR_VNODE = 10L + 27L * 256L,
  SQLITE_IOERR_AUTH = 10L + 28L * 256L,
  SQLITE_IOERR_BEGIN_ATOMIC = 10L + 29L * 256L,
  SQLITE_IOERR_COMMIT_ATOMIC = 10L + 30L * 256L,
  SQLITE_IOERR_ROLLBACK_ATOMIC = 10L + 31L * 256L,
  SQLITE_IOERR_DATA = 10L + 32L * 256L,
  SQLITE_IOERR_CORRUPTFS = 10L + 33L * 256L,
  SQLITE_IOERR_IN_PAGE = 10L + 34L * 256L,
  SQLITE_IOERR_BADKEY = 10L + 35L * 256L,
  SQLITE_IOERR_CODEC = 10L + 36L * 256L,
  SQLITE_LOCKED_SHAREDCACHE = 6L + 1L * 256L,
  SQLITE_LOCKED_VTAB = 6L + 2L * 256L,
  SQLITE_BUSY_RECOVERY = 5L + 1L * 256L,
  SQLITE_BUSY_SNAPSHOT = 5L + 2L * 256L,
  SQLITE_BUSY_TIMEOUT = 5L + 3L * 256L,
  SQLITE_CANTOPEN_NOTEMPDIR = 14L + 1L * 256L,
  SQLITE_CANTOPEN_ISDIR = 14L + 2L * 256L,
  SQLITE_CANTOPEN_FULLPATH = 14L + 3L * 256L,
  SQLITE_CANTOPEN_CONVPATH = 14L + 4L * 256L,
  SQLITE_CANTOPEN_DIRTYWAL = 14L + 5L * 256L,
  SQLITE_CANTOPEN_SYMLINK = 14L + 6L * 256L,
  SQLITE_CORRUPT_VTAB = 11L + 1L * 256L,
  SQLITE_CORRUPT_SEQUENCE = 11L + 2L * 256L,
  SQLITE_CORRUPT_INDEX = 11L + 3L * 256L,
  SQLITE_READONLY_RECOVERY = 8L + 1L * 256L,
  SQLITE_READONLY_CANTLOCK = 8L + 2L * 256L,
  SQLITE_READONLY_ROLLBACK = 8L + 3L * 256L,
  SQLITE_READONLY_DBMOVED = 8L + 4L * 256L,
  SQLITE_READONLY_CANTINIT = 8L + 5L * 256L,
  SQLITE_READONLY_DIRECTORY = 8L + 6L * 256L,
  SQLITE_ABORT_ROLLBACK = 4L + 2L * 256L,
  SQLITE_CONSTRAINT_CHECK = 19L + 1L * 256L,
  SQLITE_CONSTRAINT_COMMITHOOK = 19L + 2L * 256L,
  SQLITE_CONSTRAINT_FOREIGNKEY = 19L + 3L * 256L,
  SQLITE_CONSTRAINT_FUNCTION = 19L + 4L * 256L,
  SQLITE_CONSTRAINT_NOTNULL = 19L + 5L * 256L,
  SQLITE_CONSTRAINT_PRIMARYKEY = 19L + 6L * 256L,
  SQLITE_CONSTRAINT_TRIGGER = 19L + 7L * 256L,
  SQLITE_CONSTRAINT_UNIQUE = 19L + 8L * 256L,
  SQLITE_CONSTRAINT_VTAB = 19L + 9L * 256L,
  SQLITE_CONSTRAINT_ROWID = 19L + 10L * 256L,
  SQLITE_CONSTRAINT_PINNED = 19L + 11L * 256L,
  SQLITE_CONSTRAINT_DATATYPE = 19L + 12L * 256L,
  SQLITE_NOTICE_RECOVER_WAL = 27L + 1L * 256L,
  SQLITE_NOTICE_RECOVER_ROLLBACK = 27L + 2L * 256L,
  SQLITE_NOTICE_RBU = 27L + 3L * 256L,
  SQLITE_WARNING_AUTOINDEX = 28L + 1L * 256L,
  SQLITE_AUTH_USER = 23L + 1L * 256L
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
# The class and the fields stay as they were;
# only the `call` changes.
# An error of a fetch is raised by `check_fetch_error()` from R instead,
# and this handler treats it the same.
#
# `rethrow()` wraps the cpp11 entry points that can raise an `RSQLite_error`.
# Base `withCallingHandlers()` rather than `rlang::try_fetch()`,
# because it runs on every `dbFetch()` and costs less.
#
# `rows`, if given, converts the `rows` field of the condition of a fetch
# as the caller converts the rows it returns.
# Its warnings are muffled,
# and if it fails, the field keeps the rows as RSQLite read them,
# so that neither a warning made an error nor a handler that exits on a warning
# replaces the SQLite error, and no row is lost.
rethrow <- function(expr, call = dbi_call(parent.frame()), rows = NULL) {
  withCallingHandlers(
    expr,
    # Raised by abort_fetch_kind(), without a call
    RSQLite_error_fetch_kind = function(cnd) {
      cnd$call <- call
      stop(cnd)
    },
    RSQLite_error = function(cnd) {
      cnd$call <- call
      if (!is.null(rows) && !is.null(cnd$rows)) {
        cnd$rows <- tryCatch(
          suppressWarnings(rows(cnd$rows)),
          error = function(e) cnd$rows
        )
      }
      stop(cnd)
    }
  )
}

# The call that invoked the frame `env`, normally a DBI method.
# S4 wraps a method that has extra formals, such as `dbFetch()`'s `row.names`,
# in a `.local()` closure; the call above that one is the DBI verb.
dbi_call <- function(env) {
  # The innermost frame of `env`, searched from the top of the stack,
  # where it normally sits a few frames down
  frames <- sys.frames()
  i <- length(frames)
  while (i > 0L && !identical(frames[[i]], env)) {
    i <- i - 1L
  }
  if (i == 0L) {
    return(NULL)
  }
  call <- sys.call(i)
  if (is.call(call) && identical(call[[1L]], quote(.local))) {
    call <- sys.call(sys.parents()[[i]])
  }
  call
}
