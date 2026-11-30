#ifndef __RSQLITE_SQLITE_CONNECTION__
#define __RSQLITE_SQLITE_CONNECTION__

#include <boost/noncopyable.hpp>
#include <boost/shared_ptr.hpp>
#include "sqlite3-cpp.h"

class DbResult;

// Connection ------------------------------------------------------------------

// Reference counted wrapper for a sqlite3* connnection which will keep the
// connection alive as long as there are references to this object alive.

// convenience typedef for shared_ptr to DbConnectionWrapper
class DbConnection;
typedef boost::shared_ptr<DbConnection> DbConnectionPtr;

class DbConnection : boost::noncopyable {
public:
  // Create a new connection handle
  DbConnection(
    const std::string& path,
    bool allow_ext,
    int flags,
    const std::string& vfs = "",
    bool with_alt_types = false,
    bool check_utf8 = false
  );
  ~DbConnection();

public:
  // Get access to the underlying sqlite3*
  sqlite3* conn() const;

  // Is the connection valid?
  bool is_valid() const;

  // Current result set:
  void set_current_result(const DbResult* pResult) const;
  void reset_current_result(const DbResult* pResult) const;
  bool is_current_result(const DbResult* pResult) const;

  // Fail if the connection is invalid
  void check_connection() const;

  // Get the last exception as a string
  std::string getException() const;

  // Copies a database
  void copy_to(const DbConnectionPtr& pDest);

  // Disconnects from a database,
  // and closes it once no Arrow stream reads from it, see add_stream()
  void disconnect();

  // An Arrow stream that reads from the connection
  // keeps it open after disconnect() until the stream has ended
  // or is released
  void add_stream();
  void remove_stream();

  // Whether the handle has been closed,
  // which a statement of an open result can still step
  bool is_closed() const;

  // Results that R no longer holds, as dbClearResult() or R's garbage
  // collector dropped them, while an Arrow stream still holds them:
  // they don't count as in use for dbDisconnect()
  void add_cleared_result(int n);
  long n_cleared_results() const;

  bool with_alt_types() const;
  bool check_utf8() const;

  void set_busy_handler(SEXP r_callback);

  bool in_transaction() const;

private:
  // NULL once disconnected
  sqlite3* pConn_;
  // The handle that disconnect() leaves open for the streams
  sqlite3* pDeferred_;
  int n_streams_;
  long n_cleared_results_;
  const bool with_alt_types_;
  const bool check_utf8_;
  SEXP busy_callback_;
  void release_callback_data();
  void close_handle(sqlite3* conn);
  static int busy_callback_helper(void* data, int num);
};

#endif  // __RSQLITE_SQLITE_CONNECTION__
