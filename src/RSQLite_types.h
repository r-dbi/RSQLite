#ifndef __RSQLITE_TYPES__
#define __RSQLITE_TYPES__

#include "RSQLite.h"

#include "DbConnection.h"
#include "DbResult.h"
#include "SqliteResult.h"

// The tag of a result's external pointer, set by result_create(),
// tells it from a connection's pointer or any other one.
inline SEXP result_tag() {
  static SEXP tag = cpp11::safe[Rf_install]("RSQLite_result");
  return tag;
}

// Fails unless x is a result's external pointer.
// It still is after the result is cleared or saved and restored,
// but holds NULL then.
inline void check_result_tag(SEXP x) {
  if (TYPEOF(x) != EXTPTRSXP || R_ExternalPtrTag(x) != result_tag()) {
    cpp11::stop("Invalid result set");
  }
}

namespace cpp11 {

template <typename T>
using enable_if_dbres_ptr =
  typename std::enable_if<std::is_same<DbResult*, T>::value, T>::type;

template <typename T>
enable_if_dbres_ptr<T> as_cpp(SEXP x) {
  check_result_tag(x);
  DbResult* result = (DbResult*)(R_ExternalPtrAddr(x));
  if (!result) {
    cpp11::stop("Invalid result set");
  }
  return result;
}

template <typename T>
using enable_if_sqliteres_ptr =
  typename std::enable_if<std::is_same<SqliteResult*, T>::value, T>::type;

template <typename T>
enable_if_sqliteres_ptr<T> as_cpp(SEXP x) {
  // result_create() makes every result a SqliteResult
  return static_cast<SqliteResult*>(as_cpp<DbResult*>(x));
}

}  // namespace cpp11

#endif
