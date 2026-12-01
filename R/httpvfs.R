#' Convenience helper for opening remote SQLite databases over HTTP/HTTPS
#'
#' @description
#' lifecycle::badge("experimental")
#'
#' Constructs a URI filename and sets the appropriate VFS and immutable flags.
#' Requires the optional http extension to be available; see [sqliteHasHttpVFS()].
#'
#' @param url Remote HTTP/HTTPS URL to a SQLite database file.
#'   It may contain a query string, as presigned URLs do.
#' @param immutable Logical, append `immutable=1` to the URI.
#' @param ... Passed through to [DBI::dbConnect()].
#' @return A [SQLiteConnection-class] object.
#' @export
#' @examplesIf FALSE
#' if (sqliteHasHttpVFS()) {
#'   con <- sqliteRemote("https://example.org/db.sqlite")
#'   dbGetQuery(con, "SELECT name FROM sqlite_master WHERE type='table'")
#'   dbDisconnect(con)
#' }
sqliteRemote <- function(url, immutable = TRUE, ...) {
  stopifnot(is.character(url), length(url) == 1L)

  if (!grepl("^https?://", url)) {
    stop("url must begin with http:// or https://", call. = FALSE)
  }

  # SQLite URI parameters are introduced after '?'.
  # If we appended them directly to the HTTP URL, they would become part of the HTTP request and can cause a 404 on static hosts.
  # Instead, wrap the URL in a SQLite file: URI.
  # SQLite decodes %HH escapes in the path of a URI filename,
  # so escaping '%', '?' and '#' passes the URL unchanged to the HTTP VFS,
  # including a query string, as in presigned URLs.
  path <- gsub("%", "%25", url, fixed = TRUE)
  path <- gsub("?", "%3F", path, fixed = TRUE)
  path <- gsub("#", "%23", path, fixed = TRUE)

  # Ensure the HTTP VFS is registered in this process; try to lazily init if needed.
  if (!sqliteHasHttpVFS()) {
    # Register via initExtension() using a throwaway in-memory connection
    tmp <- DBI::dbConnect(SQLite(), ":memory:")
    on.exit(try(DBI::dbDisconnect(tmp), silent = TRUE), add = TRUE)
    try(initExtension(tmp, "http"), silent = TRUE)
  }
  if (!sqliteHasHttpVFS()) {
    stop("HTTP VFS not available in this build", call. = FALSE)
  }

  uri <- paste0("file:", path)
  params <- c("vfs=http")
  if (isTRUE(immutable)) {
    params <- c(params, "immutable=1")
  }
  uri <- paste0(uri, "?", paste(params, collapse = "&"))

  DBI::dbConnect(
    SQLite(),
    uri,
    flags = SQLITE_RO,
    ...
  )
}
