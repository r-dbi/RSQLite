#ifndef RSQLITE_SQLITEDATAFRAME_H
#define RSQLITE_SQLITEDATAFRAME_H

#include "sqlite3-cpp.h"
#include "DbDataFrame.h"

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

  // A data frame takes every row, see SqliteResultImpl::fetch_loop()
  bool takes_row() const {
    return true;
  }
};

#endif  // RSQLITE_SQLITEDATAFRAME_H
