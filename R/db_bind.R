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
