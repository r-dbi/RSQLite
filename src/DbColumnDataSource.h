#ifndef DB_COLUMNDATASOURCE_H
#define DB_COLUMNDATASOURCE_H

#include "DbColumnDataType.h"

class DbColumnDataSource {
  const int j;

protected:
  DbColumnDataSource(const int j);

public:
  virtual ~DbColumnDataSource();

public:
  virtual DATA_TYPE get_data_type() const = 0;
  virtual DATA_TYPE get_decl_data_type() const = 0;

  virtual bool is_null() const = 0;

  virtual int fetch_bool() const = 0;
  virtual int fetch_int() const = 0;
  virtual int64_t fetch_int64() const = 0;
  virtual double fetch_real() const = 0;
  virtual SEXP fetch_string() const = 0;
  virtual SEXP fetch_blob() const = 0;
  virtual double fetch_date() const = 0;
  virtual double fetch_datetime_local() const = 0;
  virtual double fetch_datetime() const = 0;
  virtual double fetch_time() const = 0;

  // The number of values that fetch_string() replaced by NA
  virtual int64_t get_n_invalid_strings() const;

  // Whether a 64-bit integer is outside the range of an R integer
  static bool needs_64_bit(const int64_t ret);

protected:
  int get_j() const;
};

#endif  // DB_COLUMNDATASOURCE_H
