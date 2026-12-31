# The next Arrow chunk of at most `n` rows of the result `ptr`, all of them for -1,
# as a nanoarrow_array of a struct type, see result_fetch_arrow_chunk(),
# with one warning for each column and kind of the values
# that the types of the columns changed, see src/SqliteArrowColumn.h.
# `schema`, a nanoarrow_schema of a struct type, requests the types
# of the columns by position, see requested_arrow_kinds() in src/result.cpp,
# and so does the list of resolve_arrow_schema(), with NULL for a column to infer;
# with NULL, the first chunk of the execution decides them.
# Only the types of its children count: the columns keep their names,
# are always nullable, and carry no metadata or flags of `schema`.
#
# The warnings come once the fetch has returned and the chunk is complete,
# as plain warnings without a call, like those of dbFetch().
# Their handlers find the result as the fetch left it:
# they can clear it or fetch from it.
# A warning made an error, as with options(warn = 2),
# a handler that exits, or a failure to build the warnings
# hands the chunk back to the result, see result_keep_arrow_chunk():
# the next fetch returns it, without warning again.
fetch_arrow_chunk_warn <- function(ptr, n, schema = NULL) {
  flush_thread_warnings(ptr)
  out <- result_fetch_arrow_chunk(ptr, n, schema)
  if (!is.null(out$coercions)) {
    returned <- FALSE
    on.exit(
      if (!returned) result_keep_arrow_chunk(ptr, out$chunk, out$execution)
    )
    warn_coercions(out$coercions)
    returned <- TRUE
  }
  out$chunk
}

# Raises the warnings about the values of the Arrow chunks that a stream
# of the result `ptr` read on another thread, see src/SqliteArrowStream.cpp,
# before R's calls on the result, once,
# with those of results of its connection that R no longer holds,
# see flush_connection_warnings().
# Raised here, not in C++: a handler may clear the result,
# and the call that follows finds it cleared.
# Fails at once while another thread reads a stream of the result.
flush_thread_warnings <- function(ptr) {
  coercions <- result_take_thread_coercions(ptr)
  if (!is.null(coercions)) {
    warn_coercions(coercions)
  }
}

# Raises the warnings about the values of the Arrow chunks that streams read
# on another thread from results of the connection `conn` that R no longer
# holds, such as the stream of dbGetQueryArrow(),
# see DbConnection::orphan_queue():
# before R's next query on the connection and after dbDisconnect(), once.
# R's calls on any result of the connection raise them too,
# see flush_thread_warnings().
flush_connection_warnings <- function(conn) {
  coercions <- connection_take_thread_coercions(conn@ptr)
  if (!is.null(coercions)) {
    warn_coercions(coercions)
  }
}

# `coercions` holds the vectors `column`, `type`, `kind`, `classes` and `count`,
# with one element for each column and kind, see coercions_as_list() in src/result.cpp
warn_coercions <- function(coercions) {
  for (i in seq_along(coercions$column)) {
    warning(
      format_coercion(
        coercions$column[[i]],
        coercions$type[[i]],
        coercions$kind[[i]],
        coercions$classes[[i]],
        coercions$count[[i]]
      ),
      call. = FALSE
    )
  }
}

# As dbFetch() words its warnings about values, such as
# "Column `x`: 2 values are not valid UTF-8 or contain NUL bytes, NA is returned".
# Unlike dbFetch(), which names the types of its R vectors, such as "string",
# and their NA, these name SQLite's storage classes, such as "text",
# and Arrow's NULL, since the chunk holds Arrow arrays, not R vectors.
format_coercion <- function(column, type, kind, classes, count) {
  # A double, which format() prints as 1e+05 from 100000 on
  n <- sprintf("%.0f", count)
  one <- count == 1
  if (kind == "invalid_utf8") {
    what <- if (one) {
      "1 value is not valid UTF-8 or contains a NUL byte"
    } else {
      paste0(n, " values are not valid UTF-8 or contain NUL bytes")
    }
    return(paste0("Column `", column, "`: ", what, ", NULL is returned"))
  }

  outcome <- switch(
    kind,
    converted = paste0("converted to ", type),
    rounded = paste0("rounded to the nearest ", type),
    truncated = paste0("truncated to ", type),
    out_of_range = paste0("out of the range of ", type, ", NULL is returned"),
    unparsable = paste0("can't be read as ", type, ", NULL is returned"),
    null_type = "in a column of the null type, NULL is returned",
    rlang::abort(paste0("Unknown kind of conversion `", kind, "`."), .internal = TRUE)
  )
  paste0(
    "Column `", column, "`: ",
    n, if (one) " value" else " values", " of type ", classes, " ",
    outcome
  )
}
