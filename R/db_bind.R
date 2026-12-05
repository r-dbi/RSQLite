#' @include SQLiteResult.R
NULL

# `call` is the DBI method that binds, for the call of an RSQLite_error.
db_bind <- function(res, params, ..., allow_named_superset,
                    call = dbi_call(parent.frame())) {
  flush_thread_warnings(res@ptr)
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
# or an object that nanoarrow converts to one, such as a data frame:
# the statement runs once per row.
# The values bind as dbBind() binds the data frame
# that nanoarrow::convert_array_stream() makes of `stream`,
# with two deliberate differences.
# A null row of a struct array binds NULL to every placeholder,
# where the data frame keeps the values of the columns.
# uint32, int64 and uint64 values bind as INTEGER,
# where the data frame holds doubles that bind as REAL.
# Named placeholders take the columns of the same name,
# anonymous and numbered ones take the columns by position,
# with the rules and errors of dbBind().
# The checks that the schema allows come before any array is read:
# a failure keeps the previous bind and leaves `stream` with its owner.
# Otherwise the result takes the stream over and reads its arrays as it runs,
# or reads it to the end first, see read_stream_first(),
# and a failure leaves the result unbound, as for dbBind().
# Called by dbBindArrow(), see ?"SQLiteResultArrow-class".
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
  flush_thread_warnings(res@ptr)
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

  bind_arrow_columns(res, stream, schema, param_indexes, call = call)
}

# Binds the columns `param_indexes` of `stream`, whose schema is `schema`,
# to the placeholders in their order, as bind_arrow_stream() does
# once it has matched the placeholders to the columns.
# Also called by dbAppendTableArrow(), whose placeholders take the columns
# by position whatever their names.
bind_arrow_columns <- function(res, stream, schema, param_indexes, call) {
  indexes <- param_indexes - 1L
  read_first <- rethrow(
    result_check_arrow_params(res@ptr, schema, indexes),
    call = call
  )
  if (read_first) {
    stream <- read_stream_first(stream, schema)
  }
  rethrow(result_bind_arrow_stream(res@ptr, stream, indexes), call = call)
  invisible(res)
}

# `stream` read to its end, as a stream of the arrays read,
# for a bind that DbResult::must_read_arrow_params_first() decides must not
# read it lazily, as it may read the connection that the bind writes to,
# or the result that the bind starts anew.
# That holds whenever another result of the connection is reading,
# also one that the stream doesn't read.
# A lazy producer that fetches from `res` itself fails on the bind's busy guard,
# and statements that a stream starts only during the bind aren't seen.
# The arrays are held in memory until the bind has read them.
# An error of the stream is raised here, before the bind,
# which keeps the previous bind and leaves `stream` read up to the error.
read_stream_first <- function(stream, schema) {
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
