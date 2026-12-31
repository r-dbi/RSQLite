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
    bool check_utf8
  );
  virtual ~SqliteDataFrame();
};

// Row sink that collects up to `n_max_` rows of `stmt` into a data frame,
// all rows if negative.
// `types` are the result's column types, which finish() updates:
// they must outlive the sink.
class SqliteDataFrameSink : public SqliteRowSink {
  const int n_max;
  int n;
  std::vector<DATA_TYPE>& types;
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
  // Makes the data frame, without the warnings about the values if `failed`
  cpp11::sexp finish(bool failed);

  // The data frame made by finish()
  cpp11::list get_data() const;
};

#endif  // RSQLITE_SQLITEDATAFRAME_H
