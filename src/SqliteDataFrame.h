#ifndef RSQLITE_SQLITEDATAFRAME_H
#define RSQLITE_SQLITEDATAFRAME_H

#include "sqlite3-cpp.h"
#include "DbDataFrame.h"
#include "SqliteRowSink.h"

class SqliteDataFrame : public DbDataFrame {
public:
  SqliteDataFrame(
    sqlite3_stmt* stmt,
    std::vector<std::string> names,
    const int n_max_,
    const std::vector<DATA_TYPE>& types,
    bool with_alt_types,
    bool check_utf8,
    FetchWarnings* value_warnings
  );
  virtual ~SqliteDataFrame();
};

// Row sink that collects up to `n_max_` rows of `stmt` into a data frame,
// all rows if negative.
// `types` are the result's column types, which finish() updates:
// they must outlive the sink.
// The warnings about the values are collected, not raised,
// so that a warning made an error or a handler that exits
// leaves the fetch after it has ended and the result is no longer busy:
// it loses the rows of that fetch only, see result_fetch().
class SqliteDataFrameSink : public SqliteRowSink {
  const int n_max;
  int n;
  std::vector<DATA_TYPE>& types;
  // Before `data`, whose columns add to it
  FetchWarnings warnings;
  SqliteDataFrame data;
  cpp11::list out;

public:
  SqliteDataFrameSink(
    sqlite3_stmt* stmt,
    const std::vector<std::string>& names,
    const int n_max_,
    std::vector<DATA_TYPE>& types_,
    bool with_alt_types,
    bool check_utf8
  );

  // SqliteRowSink
  void append();
  int64_t remaining() const;
  // Makes the data frame, and the warnings about the columns unless `failed`
  cpp11::sexp finish(bool failed);

  // The data frame made by finish()
  cpp11::list get_data() const;
  // Moves the warnings to `out`:
  // those about the values that a date or time column couldn't convert,
  // row by row, then those about the columns, made by finish().
  // A message that repeats in a row takes one entry with a count;
  // messages that alternate take one entry per switch,
  // so that memory then grows with the number of switches.
  void take_warnings(FetchWarnings& out);
};

#endif  // RSQLITE_SQLITEDATAFRAME_H
