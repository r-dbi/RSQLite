#ifndef DB_COLUMN_H
#define DB_COLUMN_H

#include <cpp11.hpp>
#include <set>
#include <string>
#include <vector>

#include "DbColumnDataType.h"
#include "DbColumnDataSourceFactory.h"
#include <boost/shared_ptr.hpp>
#include <boost/ptr_container/ptr_vector.hpp>

class DbColumnDataSourceFactory;
class DbColumnDataSource;
class DbColumnStorage;

class DbColumn {
private:
  boost::shared_ptr<DbColumnDataSource> source;
  boost::ptr_vector<DbColumnStorage> storage;
  int n;
  std::set<DATA_TYPE> data_types_seen;

public:
  DbColumn(
    DATA_TYPE dt_,
    const int n_max_,
    DbColumnDataSourceFactory* factory,
    const int j
  );
  ~DbColumn();

public:
  void set_col_value();
  // The type that set_col_value() gives the column for the current row,
  // decided without reading the value
  DATA_TYPE peek_type() const;
  void finalize(const int n_);
  // Appends the warnings about the values of the column to `warnings`
  void add_type_conflict_warning(
    const std::string& name,
    std::vector<std::string>& warnings
  ) const;
  void add_invalid_string_warning(
    const std::string& name,
    std::vector<std::string>& warnings
  ) const;

  operator SEXP() const;
  DATA_TYPE get_type() const;
  static const char* format_data_type(const DATA_TYPE dt);

private:
  DbColumnStorage* get_last_storage();
  const DbColumnStorage* get_last_storage() const;
};

#endif  // DB_COLUMN_H
