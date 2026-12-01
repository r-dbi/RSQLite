# The error of a fetch of a result as `kind`, "a data frame" or "Arrow arrays",
# after the result was claimed as `claimed`, the other kind,
# by a fetch or by dbSendQueryArrow():
# raised by SqliteResultImpl::claim_fetch_kind() in C++,
# without a call: rethrow() gives it the call of the DBI method.
abort_fetch_kind <- function(kind, claimed) {
  rlang::abort(
    c(
      paste0(
        "Can't fetch a result as ", kind,
        " that is fetched as ", claimed, "."
      ),
      i = "Fetch each result in one way only, or send the query again."
    ),
    class = "RSQLite_error_fetch_kind",
    call = NULL
  )
}
