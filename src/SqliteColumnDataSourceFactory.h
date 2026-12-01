#ifndef RSQLITE_SQLITECOLUMNFACTORY_H
#define RSQLITE_SQLITECOLUMNFACTORY_H

#include <vector>
#include "sqlite3-cpp.h"
#include "DbColumnDataSourceFactory.h"

class SqliteColumnDataSourceFactory : public DbColumnDataSourceFactory {
  sqlite3_stmt* stmt;
  bool with_alt_types;
  bool check_utf8;
  std::vector<const char*>* value_warnings;

public:
  SqliteColumnDataSourceFactory(
    sqlite3_stmt* stmt_,
    bool with_alt_types_,
    bool check_utf8_,
    std::vector<const char*>* value_warnings_
  );
  ~SqliteColumnDataSourceFactory();

public:
  DbColumnDataSource* create(const int j);
};

#endif  // RSQLITE_SQLITECOLUMNFACTORY_H
