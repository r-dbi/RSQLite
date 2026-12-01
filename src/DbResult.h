#ifndef __RDBI_DB_RESULT__
#define __RDBI_DB_RESULT__

#include <boost/noncopyable.hpp>
#include <boost/shared_ptr.hpp>
#include <boost/scoped_ptr.hpp>
#include <cstdint>

#include "DbResultImplDecl.h"

class DbConnection;
typedef boost::shared_ptr<DbConnection> DbConnectionPtr;
class SqliteRowSink;
struct ArrowArray;
struct ArrowSchema;

// How the rows of a result are fetched, see DbResult::claim_fetch_kind()
enum FETCH_KIND { FK_NONE, FK_DATA_FRAME, FK_ARROW };

// Owned by the external pointer of a result, see result_create()
class DbResult;
typedef boost::shared_ptr<DbResult> DbResultPtr;

// DbResult --------------------------------------------------------------------

class DbResult : boost::noncopyable {
  DbConnectionPtr pConn_;
  // Set while a fetch, a bind or reading the column info runs,
  // see run_guarded() in DbResult.cpp
  bool busy_;
  // The kind of fetch that claimed the result, FK_NONE until one does
  FETCH_KIND fetch_kind_;

protected:
  boost::scoped_ptr<DbResultImpl> impl;

protected:
  DbResult(const DbConnectionPtr& pConn);

public:
  // Virtual, because a DbResultPtr deletes a SqliteResult through a DbResult*
  virtual ~DbResult();

public:
  void close();

  bool complete() const;
  bool is_active() const;
  bool busy() const;
  int64_t n_rows_fetched();
  int64_t n_rows_affected();

  void bind(const cpp11::list& params);
  cpp11::list fetch(int n_max = -1);
  // Fetches at most `n_max` rows, all of them if negative,
  // into a struct array and its schema
  void fetch_arrow_chunk(
    struct ArrowArray* array,
    struct ArrowSchema* schema,
    int64_t n_max
  );
  // Fetches into a sink other than a data frame's, see SqliteRowSink.h,
  // without claiming the result for a kind of fetch
  void fetch_into(SqliteRowSink& sink);

  cpp11::list get_column_info();

private:
  void validate_params(const cpp11::list& params) const;
  void claim_fetch_kind(FETCH_KIND kind);
};

#endif  // __RDBI_DB_RESULT__
