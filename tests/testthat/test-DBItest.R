# Also copied into DBI
skip_on_cran()
skip_if_not_installed("DBItest")

DBItest::test_all(
  skip = c(
    if (getRversion() < "4.0") "stream_bind_too_many",
    # Integer columns are int64 in RSQLite's Arrow arrays, as SQLite's integers,
    # which nanoarrow converts to double:
    # these tests expect the integer vectors that they wrote,
    # see ?"SQLiteResultArrow-class"
    "arrow_read_table_arrow",
    "arrow_read_table_arrow_empty",
    "arrow_(write|append)_table_arrow_roundtrip_(integer|logical|character|blob|mixed)"
  )
)
