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

// The tag of a connection's external pointer, set by connection_connect(),
// tells it from a result's pointer or any other one.
inline SEXP connection_tag() {
  static SEXP tag = cpp11::safe[Rf_install]("RSQLite_connection");
  return tag;
}

// Fails unless x is a connection's external pointer.
// It still is after the connection is saved and restored,
// but holds NULL then.
inline void check_connection_tag(SEXP x) {
  if (TYPEOF(x) != EXTPTRSXP || R_ExternalPtrTag(x) != connection_tag()) {
    cpp11::stop("Invalid connection");
  }
}

// Defined in result.cpp
void raise_thread_coercions(DbResult* res);

namespace cpp11 {

template <typename T>
using enable_if_dbconnection_ptr =
  typename std::enable_if<std::is_same<DbConnectionPtr*, T>::value, T>::type;

template <typename T>
enable_if_dbconnection_ptr<T> as_cpp(SEXP x) {
  // Saved and restored, also without the tag, as in connection_valid()
  if (TYPEOF(x) == EXTPTRSXP && R_ExternalPtrAddr(x) == NULL) {
    cpp11::stop("Invalid or closed connection");
  }
  check_connection_tag(x);
  return (DbConnectionPtr*)(R_ExternalPtrAddr(x));
}

template <typename T>
using enable_if_dbres_ptr =
  typename std::enable_if<std::is_same<DbResult*, T>::value, T>::type;

// Raises the warnings that a read of an Arrow stream of the result
// on another thread left, and fails while such a read runs,
// see raise_thread_coercions() in result.cpp
template <typename T>
enable_if_dbres_ptr<T> as_cpp(SEXP x) {
  check_result_tag(x);
  DbResultPtr* result = (DbResultPtr*)(R_ExternalPtrAddr(x));
  if (!result || !result->get()) {
    cpp11::stop("Invalid result set");
  }
  raise_thread_coercions(result->get());
  return result->get();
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
