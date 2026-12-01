#ifndef DB_DATAFRAME_H
#define DB_DATAFRAME_H

#include <boost/container/stable_vector.hpp>
#include <boost/scoped_ptr.hpp>
#include "DbColumnDataType.h"
#include "DbFetchWarnings.h"

class DbColumn;
class DbColumnDataSourceFactory;

class DbDataFrame {
  boost::scoped_ptr<DbColumnDataSourceFactory> factory;
  const int n_max;
  int i;
  boost::container::stable_vector<DbColumn> data;
  std::vector<std::string> names;

public:
  DbDataFrame(
    DbColumnDataSourceFactory* factory,
    std::vector<std::string> names,
    const int n_max_,
    const std::vector<DATA_TYPE>& types
  );
  virtual ~DbDataFrame();

public:
  void set_col_values();
  bool advance();

  // Appends the warnings about the columns to `warnings`, unless NULL,
  // as for the rows of a fetch that fails
  cpp11::list get_data(
    std::vector<DATA_TYPE>& types,
    FetchWarnings* warnings
  );
  // A data frame of zero rows, with the column types that set_col_values()
  // would give the columns for the current row,
  // or that they have if the statement is on no row.
  // Reads no value: reading converts it, which can give warnings
  // and change the storage class SQLite reports to the fetch that returns it.
  cpp11::list peek_data(std::vector<DATA_TYPE>& types, bool has_row);
  size_t get_ncols() const;

private:
  void finalize_cols();
  cpp11::list make_data_frame(cpp11::writable::list out) const;
};

#endif  // DB_DATAFRAME_H
