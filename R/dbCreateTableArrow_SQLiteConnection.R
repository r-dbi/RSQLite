#' @include SQLiteResultArrow.R
NULL

#' @rdname SQLiteResultArrow-class
#' @usage NULL
dbCreateTableArrow_SQLiteConnection <- function(conn, name, value, ..., temporary = FALSE) {
  call <- dbi_call(environment())
  rlang::check_dots_empty(call = call)
  rlang::check_installed("nanoarrow", call = call)
  check_flag(temporary, call = call)
  name <- quote_table_name(conn, name, call = call)
  if (!inherits(value, "nanoarrow_schema")) {
    value <- nanoarrow::infer_nanoarrow_schema(value)
  }
  fields <- arrow_field_types(conn, value, call = call)
  dbCreateTable(conn, name, fields, temporary = temporary)
}
#' @rdname SQLiteResultArrow-class
#' @export
setMethod("dbCreateTableArrow", "SQLiteConnection", dbCreateTableArrow_SQLiteConnection)

# The SQLite type of each field of `schema`, a nanoarrow_schema of a struct type,
# named by the fields:
# the type that dbCreateTable() gives the column of the data frame
# that nanoarrow converts the field to, as DBI's default method does,
# except INTEGER rather than REAL for uint32, int64 and uint64,
# also as the values of a dictionary,
# which bind_arrow_columns() binds as integers.
arrow_field_types <- function(conn, schema, call) {
  if (!identical(schema$format, "+s") || length(schema$children) == 0L) {
    rlang::abort(
      "`value` must have an Arrow schema of a struct type with at least one field.",
      call = call
    )
  }
  ptype <- nanoarrow::infer_nanoarrow_ptype(schema)
  types <- db_data_types(conn, ptype)
  types[arrow_integer_fields(schema)] <- "INTEGER"
  types
}

# Whether each field of the struct `schema` is of uint32, int64 or uint64,
# also as the values of a dictionary,
# which nanoarrow converts to doubles by default
arrow_integer_fields <- function(schema) {
  vlapply(schema$children, function(field) {
    if (!is.null(field$dictionary)) {
      field <- field$dictionary
    }
    nanoarrow::nanoarrow_schema_parse(field)$type %in% c("uint32", "int64", "uint64")
  })
}
