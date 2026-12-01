#include "pch.h"
#include "RSQLite_types.h"
#include "SqliteError.h"

[[cpp11::register]]
void extension_load(
  DbConnectionPtr* con,
  const std::string& file,
  const std::string& entry_point
) {
  with_sqlite_errors([&] {
    sqlite3* conn = (*con)->conn();
    char* zErrMsg = NULL;
    check_no_busy_unwind();
    int rc =
      sqlite3_load_extension(conn, file.c_str(), entry_point.c_str(), &zErrMsg);
    // Loading may wait for a lock, see continue_busy_unwind()
    if (rc != SQLITE_OK && rsqlite_busy_unwind_pending()) {
      sqlite3_free(zErrMsg);
      continue_busy_unwind();
    }
    if (rc != SQLITE_OK) {
      std::string err_msg = zErrMsg;
      sqlite3_free(zErrMsg);
      // sqlite3_load_extension() doesn't set the error code on the connection,
      // so the code comes from its return value.
      throw SqliteError("Failed to load extension: " + err_msg, rc);
    }
  });
}
