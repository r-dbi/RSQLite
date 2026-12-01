#ifndef RSQLITE_SQLITECOLUMNDATASOURCE_H
#define RSQLITE_SQLITECOLUMNDATASOURCE_H

#include "sqlite3-cpp.h"
#include "DbFetchWarnings.h"
#include "DbColumnDataSource.h"

class SqliteColumnDataSource : public DbColumnDataSource {
  sqlite3_stmt* stmt;
  const bool with_alt_types;
  const bool check_utf8;
  // Text and blob values that fetch_string() replaced by NA
  mutable int64_t n_invalid_strings;
  // The warnings about the values that fetch_date(), fetch_time() and
  // fetch_datetime_local() replaced by NA, one for each value, counted in runs,
  // shared by the columns of a data frame and raised after the fetch,
  // see SqliteDataFrameSink and DbFetchWarnings.h
  FetchWarnings* value_warnings;

public:
  SqliteColumnDataSource(
    sqlite3_stmt* stmt,
    const int j,
    bool with_alt_types,
    bool check_utf8,
    FetchWarnings* value_warnings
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

  // A time or a timestamp as written, before its UTC offset is applied,
  // and whether an offset or `Z` follows, in seconds east of UTC.
  // A timestamp is in microseconds since 1970-01-01 00:00:00.
  // A time is a signed duration in microseconds as written,
  // so '-01:30:00' gives -5400000000 and '25:00:00.000001' gives 90000000001;
  // only with an offset is it a time of day, at most 24:00:00.
  struct ParsedTime {
    int64_t micros;
    bool has_offset;
    int offset_secs;
  };

  // The parsers of the text that fetch_date(), fetch_time() and
  // fetch_datetime_local() read, without their warnings:
  // false if `text` can't be parsed,
  // and the outputs are then unspecified, possibly written in part.
  // `text` must not be NULL:
  // fetch_text() raises the out-of-memory error for a NULL from SQLite.
  // A date is parsed into days since 1970-01-01.
  static bool parse_date(const char* text, int64_t& days);
  static bool parse_time(const char* text, ParsedTime& tm);
  static bool parse_datetime_local(const char* text, ParsedTime& dttm);

  // The type of a column declared as `decl_type`, NULL for an expression,
  // which get_data_type() takes over the values with `with_alt_types`
  // for DT_DATE, DT_TIME and DT_DATETIME:
  // DATE, TIME, and DATETIME or TIMESTAMP, in any case.
  // Otherwise the type of the declared affinity, DT_BOOL for an expression.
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
