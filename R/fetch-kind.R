# The error of a fetch of a result as `kind`, "a data frame" or "Arrow arrays",
# after the result was claimed by a fetch as `claimed`, the other kind:
# raised by SqliteResultImpl::claim_fetch_kind() in C++.
abort_fetch_kind <- function(kind, claimed) {
  rlang::abort(
    c(
      paste0(
        "Can't fetch a result as ", kind,
        " after fetching it as ", claimed, "."
      ),
      i = "Fetch each result in one way only, or send the query again."
    ),
    class = "RSQLite_error_fetch_kind",
    call = NULL
  )
}
