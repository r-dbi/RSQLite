#' @include SQLiteResult.R
NULL

# `call` is the DBI method that binds, for the call of an RSQLite_error.
db_bind <- function(res, params, ..., allow_named_superset,
                    call = dbi_call(parent.frame())) {
  placeholder_names <- result_get_placeholder_names(res@ptr)

  if (is_unnamed_placeholders(placeholder_names)) {
    if (any(nzchar(names(params)))) {
      stopc("Cannot use named parameters for anonymous/numbered placeholders")
    }
  } else {
    param_indexes <- match_placeholders(
      placeholder_names,
      params,
      allow_named_superset
    )
    params <- unname(params[param_indexes])
  }

  params <- factor_to_string(params, warn = TRUE)
  params <- string_to_utf8(params)

  rethrow(result_bind(res@ptr, params), call = call)
  invisible(res)
}

# Binds the rows of `stream`, a nanoarrow_array_stream of struct arrays
# or an object that nanoarrow converts to one, such as a data frame,
# as dbBind() binds the rows of a data frame:
# the statement runs once per row.
# Named placeholders take the columns of the same name,
# anonymous and numbered ones take the columns by position,
# with the rules and errors of dbBind().
# Errors before the first row, such as a type that can't be bound,
# keep the previous bind and leave `stream` with its owner,
# unless read_connection_stream() has read it;
# otherwise the result takes the stream over and reads its arrays as it runs,
# and a failure leaves the result unbound, as for dbBind().
# Internal for now: no DBI method calls it yet.
bind_arrow_stream <- function(res, stream, call = dbi_call(parent.frame())) {
  stream <- nanoarrow::as_nanoarrow_array_stream(stream)
  schema <- nanoarrow::infer_nanoarrow_schema(stream)
  if (!identical(schema$format, "+s")) {
    stopc(
      "Parameters must be an Arrow stream of struct arrays, ",
      "with a column per placeholder."
    )
  }
  columns <- schema$children
  placeholder_names <- result_get_placeholder_names(res@ptr)

  if (is_unnamed_placeholders(placeholder_names)) {
    if (any(nzchar(names(columns)))) {
      stopc("Cannot use named parameters for anonymous/numbered placeholders")
    }
    param_indexes <- seq_along(columns)
  } else {
    param_indexes <- match_placeholders(
      placeholder_names,
      columns,
      allow_named_superset = FALSE
    )
  }

  stream <- read_connection_stream(res, stream, schema)
  rethrow(
    result_bind_arrow_stream(res@ptr, stream, param_indexes - 1L),
    call = call
  )
  invisible(res)
}

# An Arrow stream of RSQLite that reads a result on the connection of `res`,
# also `res` itself, as a stream that is read to the end now, before `res` runs.
# Read as the rows are bound, its query would see the rows that `res` writes:
# an INSERT into the table that the stream reads could read its own rows
# and never end.
# Its arrays are held in memory until the bind has read them,
# and an error of the stream is raised here, which keeps the previous bind.
# Any other stream is returned as it is and read as the rows are bound,
# also one that wraps a stream of RSQLite, which can't be recognized.
read_connection_stream <- function(res, stream, schema) {
  if (!result_arrow_stream_shares_connection(res@ptr, stream)) {
    return(stream)
  }
  arrays <- nanoarrow::collect_array_stream(
    stream,
    schema = schema,
    validate = FALSE
  )
  stream$release()
  nanoarrow::basic_array_stream(arrays, schema = schema, validate = FALSE)
}

# Whether the placeholders take their parameters by position:
# anonymous or numbered placeholders, which can't be mixed with named ones.
is_unnamed_placeholders <- function(placeholder_names) {
  empty <- placeholder_names == ""
  numbers <- grepl("^[1-9][0-9]*$", placeholder_names)

  if (any(empty) && !all(empty)) {
    stopc("Cannot mix anonymous and named/numbered placeholders in query")
  }

  if (any(numbers) && !all(numbers)) {
    stopc("Cannot mix numbered and named placeholders in query")
  }

  any(empty) || any(numbers)
}

# The position of each placeholder among the elements of `params`, by name.
# `params` is any vector or list whose names are matched,
# not a vector of the names themselves.
# An element that no placeholder uses, such as any element of an unnamed list,
# is an error, or a warning with `allow_named_superset`.
match_placeholders <- function(
  placeholder_names,
  params,
  allow_named_superset
) {
  param_names <- names(params)
  param_indexes <- match(placeholder_names, param_names)
  if (any(is.na(param_indexes))) {
    stopc(
      "No value given for placeholder ",
      paste0(placeholder_names[is.na(param_indexes)], collapse = ", ")
    )
  }
  unmatched_param_indexes <- setdiff(seq_along(params), param_indexes)
  if (length(unmatched_param_indexes) > 0L) {
    if (allow_named_superset) {
      errorc <- warningc
    } else {
      errorc <- stopc
    }

    errorc(
      "Named parameters not used in query: ",
      paste0(param_names[unmatched_param_indexes], collapse = ", ")
    )
  }

  param_indexes
}

convert_bigint <- function(df, bigint) {
  if (bigint == "integer64") {
    return(df)
  }
  is_int64 <- which(vlapply(df, inherits, "integer64"))
  if (length(is_int64) == 0) {
    return(df)
  }

  as_bigint <- switch(bigint,
    integer = as.integer,
    numeric = as.numeric,
    character = as.character
  )

  df[is_int64] <- suppressWarnings(lapply(df[is_int64], as_bigint))
  df
}
