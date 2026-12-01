# The column types that `schema` requests for the columns of the SQLiteResult `res`,
# for the `schema` argument of the DBI Arrow methods, see ?"SQLiteResultArrow-class":
# a list of class RSQLite_requested_types with one element for each column of `res`,
# the nanoarrow_schema of the field that requests its type,
# or NULL for a column whose type the first chunk infers;
# NULL for a NULL `schema`.
# `schema` is anything that nanoarrow::as_nanoarrow_schema() converts, of a struct type.
# Fields with names take the columns of those names, the other columns are inferred;
# fields that all have empty names take the columns by position, one for each column.
# Reads no row; requested_arrow_kinds() in src/result.cpp checks the types.
resolve_arrow_schema <- function(res, schema, call) {
  if (is.null(schema)) {
    return(NULL)
  }
  rlang::check_installed("nanoarrow", call = call)
  schema <- tryCatch(
    nanoarrow::as_nanoarrow_schema(schema),
    error = function(e) {
      rlang::abort(
        "`schema` must be an Arrow schema, or an object that `nanoarrow::as_nanoarrow_schema()` converts to one.",
        parent = e,
        call = call
      )
    }
  )
  if (!identical(schema$format, "+s")) {
    rlang::abort(
      paste0("`schema` must be an Arrow schema of a struct type, not of type ", nanoarrow::nanoarrow_schema_parse(schema)$type, "."),
      call = call
    )
  }

  fields <- unname(schema$children)
  field_names <- vapply(fields, function(field) field$name %||% "", character(1))
  columns <- with_call(result_column_names(res@ptr), call)

  if (length(fields) > 0L && all(field_names == "")) {
    if (length(fields) != length(columns)) {
      rlang::abort(
        c(
          paste0(
            "`schema` has ", length(fields), " ", plural(length(fields), "field"),
            " without names, the result has ", length(columns), " ", plural(length(columns), "column"), "."
          ),
          i = "Fields without names take the columns by position, one field for each column."
        ),
        call = call
      )
    }
    return(structure(fields, class = "RSQLite_requested_types"))
  }

  if (any(field_names == "")) {
    rlang::abort(
      c(
        "The fields of `schema` must all have names or all have none.",
        i = "Fields with names take the columns of those names, fields without names take all columns by position."
      ),
      call = call
    )
  }
  duplicated_names <- unique(field_names[duplicated(field_names)])
  if (length(duplicated_names) > 0L) {
    rlang::abort(
      paste0("`schema` has more than one field named ", backticks(duplicated_names), "."),
      call = call
    )
  }
  unknown <- setdiff(field_names, columns)
  if (length(unknown) > 0L) {
    rlang::abort(
      c(
        paste0("`schema` names ", plural(length(unknown), "a column", "columns"), " that the result doesn't have: ", backticks(unknown), "."),
        i = paste0("The result has the ", plural(length(columns), "column", "columns"), " ", backticks(columns), ".")
      ),
      call = call
    )
  }
  ambiguous <- intersect(field_names, columns[duplicated(columns)])
  if (length(ambiguous) > 0L) {
    rlang::abort(
      c(
        paste0("The result has more than one column named ", backticks(ambiguous), "."),
        i = "Request their types with fields without names, which take the columns by position."
      ),
      call = call
    )
  }

  requested <- vector("list", length(columns))
  requested[match(field_names, columns)] <- fields
  structure(requested, class = "RSQLite_requested_types")
}

# Checks that the fetches of the SQLiteResultArrow `res` can build the types
# that `schema` requests, see resolve_arrow_schema(),
# and keeps them for this and later fetches of `res`, also of later executions,
# instead of those of an earlier request.
# Does nothing for a NULL `schema`.
# Fails before any row is read, and leaves `res` as it was:
# after the first chunk of an execution, the requested types must be those
# that it has fixed, see SqliteResultImpl::check_arrow_request().
request_arrow_schema <- function(res, schema, call) {
  if (is.null(schema)) {
    return(invisible(res))
  }
  result <- res@result
  requested <- resolve_arrow_schema(result, schema, call)
  with_call(result_check_arrow_request(result@ptr, requested), call)
  res@request$schema <- requested
  invisible(res)
}

# Evaluates `expr`, and raises an error that isn't classed as RSQLite's
# with the call `call` of the DBI method, such as the errors of the C++ code
with_call <- function(expr, call) {
  withCallingHandlers(
    rethrow(expr, call = call),
    error = function(e) {
      if (!inherits(e, "rlang_error")) {
        rlang::abort(conditionMessage(e), call = call)
      }
    }
  )
}

plural <- function(n, one, other = paste0(one, "s")) {
  if (n == 1) one else other
}

backticks <- function(x) {
  paste0("`", x, "`", collapse = ", ")
}
