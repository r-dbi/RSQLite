#ifndef RSQLITE_SQLITECOLUMNDATASOURCE_H
#define RSQLITE_SQLITECOLUMNDATASOURCE_H

#include "sqlite3-cpp.h"
#include "DbColumnDataSource.h"

class SqliteColumnDataSource : public DbColumnDataSource {
  sqlite3_stmt* stmt;
  const bool with_alt_types;
  const bool check_utf8;
  // Text and blob values that fetch_string() replaced by NA
  mutable int64_t n_invalid_strings;

public:
  SqliteColumnDataSource(
    sqlite3_stmt* stmt,
    const int j,
    bool with_alt_types,
    bool check_utf8
  );

public:
  virtual DATA_TYPE get_data_type() const;
  virtual DATA_TYPE get_decl_data_type() const;

  virtual bool is_null() const;

  virtual int fetch_bool() const;
  virtual int fetch_int() const;
  virtual int64_t fetch_int64() const;
  virtual double fetch_real() const;
  virtual SEXP fetch_string() const;
  virtual SEXP fetch_blob() const;
  virtual double fetch_date() const;
  virtual double fetch_datetime_local() const;
  virtual double fetch_datetime() const;
  virtual double fetch_time() const;

  virtual int64_t get_n_invalid_strings() const;

  // The parsers of the text that fetch_date(), fetch_time() and
  // fetch_datetime_local() read, without their warning:
  // false if `text` can't be parsed.
  // A date is parsed into days since 1970-01-01, a time into microseconds,
  // and a timestamp into microseconds since 1970-01-01 00:00:00.
  static bool parse_date(const char* text, int64_t& days);
  static bool parse_time(const char* text, int64_t& micros);
  static bool parse_datetime_local(const char* text, int64_t& micros);

  // The type of a column declared as `decl_type`, which is NULL for an
  // expression: with `with_alt_types`, DT_DATE, DT_TIME or DT_DATETIME
  // for DATE, TIME, and DATETIME or TIMESTAMP, otherwise from the affinity
  static DATA_TYPE datatype_from_decltype(
    const char* decl_type,
    bool with_alt_types
  );

private:
  SEXP fetch_checked_string(const int field_type) const;
  const char* fetch_text() const;
  void check_out_of_memory(const void* data) const;

  sqlite3_stmt* get_stmt() const;

  int get_column_type() const;

  static bool needs_64_bit(const int64_t ret);
};

#endif  // RSQLITE_SQLITECOLUMNDATASOURCE_H
