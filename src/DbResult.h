#ifndef __RDBI_DB_RESULT__
#define __RDBI_DB_RESULT__

#include <boost/noncopyable.hpp>
#include <boost/shared_ptr.hpp>
#include <boost/scoped_ptr.hpp>
#include <cstdint>
#include <memory>
#include <stdexcept>
#include <vector>

#include "DbResultImplDecl.h"
#include "SqliteArrowCoercion.h"

class DbConnection;
typedef boost::shared_ptr<DbConnection> DbConnectionPtr;
class SqliteRowSink;
struct ArrowArray;
struct ArrowSchema;
struct ArrowArrayStream;

// Shared by the external pointer of a result, see result_create(),
// and the Arrow streams that read it, see SqliteArrowStream.cpp.
class DbResult;
typedef std::shared_ptr<DbResult> DbResultPtr;

// The result that `stream` reads, if it is an Arrow stream of RSQLite
// that hasn't ended, failed or been released, see SqliteArrowStream.cpp
const DbResult* arrow_stream_result(const struct ArrowArrayStream* stream);

// The error of an Arrow fetch of an execution
// that an interrupt has ended, see SqliteResultImpl::check_interrupt()
class ArrowFetchInterrupted : public std::runtime_error {
public:
  ArrowFetchInterrupted();
};

// DbResult --------------------------------------------------------------------

class DbResult : boost::noncopyable {
  DbConnectionPtr pConn_;
  // Set while a fetch, a bind or reading the column info runs,
  // see run_guarded() in DbResult.cpp
  bool busy_;
  // Set by drop_r_share()
  bool r_dropped_;
  bool cleared_;
  // The Arrow streams that hold the result, see add_stream()
  int n_streams_;

protected:
  boost::scoped_ptr<DbResultImpl> impl;

protected:
  DbResult(const DbConnectionPtr& pConn);

public:
  // Virtual, because a DbResultPtr deletes a SqliteResult through a DbResult*
  virtual ~DbResult();

public:
  void close();
  // For dbClearResult(), with `cleared`, and for R's garbage collector,
  // which drop R's share of the result while an Arrow stream may hold another.
  // The result no longer counts as in use for dbDisconnect().
  // Clearing finalizes the statement at once,
  // and a stream fails from then on, see SqliteArrowStream.cpp;
  // otherwise the last share frees the statement.
  void drop_r_share(bool cleared);
  bool cleared() const;
  // An Arrow stream that holds the result keeps its connection open,
  // see DbConnection::add_stream()
  void add_stream();
  void remove_stream();

  bool complete() const;
  bool is_active() const;
  bool busy() const;
  int64_t n_rows_fetched();
  int64_t n_rows_affected();

  void bind(const cpp11::list& params);
  // See SqliteResultImpl::bind_arrow()
  void bind_arrow(
    struct ArrowArrayStream* stream,
    const std::vector<int>& indexes
  );
  // Checks the number and the types of the parameters from the schema
  // of `stream`, without reading its arrays,
  // and returns whether the stream must be read to its end before the bind,
  // see must_read_arrow_params_first()
  bool check_arrow_params(
    const struct ArrowArrayStream* stream,
    const struct ArrowSchema* schema,
    const std::vector<int>& indexes
  );
  cpp11::list fetch(int n_max = -1);
  // The next Arrow chunk of at most `n_max` rows, all of them if negative,
  // kept until it is handed out, see SqliteResultImpl::fetch_arrow_chunk()
  void fetch_arrow_chunk(int64_t n_max);
  const struct ArrowSchema* arrow_chunk_schema() const;
  void take_arrow_chunk(
    struct ArrowArray* array,
    struct ArrowSchema* schema,
    std::vector<ArrowCoercion>& coercions
  );
  void keep_arrow_chunk(
    struct ArrowArray* array,
    struct ArrowSchema* schema,
    std::vector<ArrowCoercion>& coercions,
    int64_t execution
  );
  int64_t executions() const;
  // See SqliteResultImpl::check_interrupt()
  bool arrow_interrupted() const;
  // See SqliteResultImpl::claim_arrow_fetch()
  void claim_arrow_fetch();
  // Fetches into a sink other than a data frame's, see SqliteRowSink.h,
  // without claiming the result for a kind of fetch
  void fetch_into(SqliteRowSink& sink);

  cpp11::list get_column_info();

private:
  bool must_read_arrow_params_first(
    const struct ArrowArrayStream* stream
  ) const;
  void validate_params(const cpp11::list& params) const;
};

#endif  // __RDBI_DB_RESULT__
