#include "pch.h"
#include "SqliteDataFrame.h"
#include "SqliteColumnDataSourceFactory.h"

SqliteDataFrame::SqliteDataFrame(
  sqlite3_stmt* stmt,
  std::vector<std::string> names,
  const int n_max_,
  const std::vector<DATA_TYPE>& types,
  bool with_alt_types,
  bool check_utf8
)
    : DbDataFrame(
        new SqliteColumnDataSourceFactory(stmt, with_alt_types, check_utf8),
        names,
        n_max_,
        types
      ) {}

SqliteDataFrame::~SqliteDataFrame() {}

SqliteDataFrameSink::SqliteDataFrameSink(
  sqlite3_stmt* stmt,
  const std::vector<std::string>& names,
  const int n_max_,
  std::vector<DATA_TYPE>& types_,
  bool with_alt_types,
  bool check_utf8
)
    : n_max(n_max_),
      n(0),
      types(types_),
      data(stmt, names, n_max_, types_, with_alt_types, check_utf8) {}

void SqliteDataFrameSink::append() {
  data.set_col_values();
  data.advance();
  ++n;
}

int64_t SqliteDataFrameSink::remaining() const {
  if (n_max < 0) {
    return -1;
  }
  return n_max - n;
}

cpp11::sexp SqliteDataFrameSink::finish(bool failed) {
  out = data.get_data(types, !failed);
  return out;
}

cpp11::list SqliteDataFrameSink::get_data() const {
  return out;
}
