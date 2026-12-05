# Values of one column as SQL literals, in the storage classes SQLite has,
# and as text that the extended types can and can't parse
column_type_values <- c(
  null = "NULL",
  int = "1",
  int64 = "1099511627776",
  real = "1.5",
  text = "'abc'",
  date = "'2020-01-02'",
  time = "'12:34:56'",
  datetime = "'2020-01-02 03:04:05'",
  blob = "X'6162'",
  invalid_blob = "X'ff'",
  invalid_text = "CAST(X'ff' AS TEXT)"
)

# Declared column types, with "" for a column without a type
# and NA for an expression, which has no declared type
column_type_decls <- c(
  "INTEGER",
  "REAL",
  "NUMERIC",
  "TEXT",
  "BLOB",
  "DATE",
  "DATETIME",
  "TIME",
  "",
  NA
)

# A result of `x` over `values`, SQL literals in this order,
# from a column declared as `decl`, or from an expression if `decl` is NA
local_column_result <- function(con, decl, values, .env = parent.frame()) {
  if (is.na(decl)) {
    if (length(values) == 0) {
      sql <- "SELECT 1 AS x WHERE 0"
    } else {
      sql <- paste("SELECT", values, "AS x", collapse = " UNION ALL ")
    }
  } else {
    dbExecute(con, paste0("CREATE TABLE t (x ", decl, ")"))
    for (value in values) {
      dbExecute(con, paste0("INSERT INTO t VALUES (", value, ")"))
    }
    sql <- "SELECT x FROM t ORDER BY rowid"
  }
  res <- dbSendQuery(con, sql)
  withr::defer(dbClearResult(res), envir = .env)
  res
}

# The R type and attributes of each column of a data frame
column_types <- function(df) {
  lapply(df, function(x) list(typeof = typeof(x), attributes = attributes(x)))
}
