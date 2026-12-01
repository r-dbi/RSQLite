#ifndef __RDBI_DB_RESULT__
#define __RDBI_DB_RESULT__

#include <boost/noncopyable.hpp>
#include <boost/shared_ptr.hpp>
#include <boost/scoped_ptr.hpp>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <vector>

#include "DbFetchWarnings.h"
#include "DbResultImplDecl.h"
#include "SqliteArrowCoercion.h"
#include "SqliteArrowKind.h"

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

// The error of an Arrow fetch of an execution
// that an interrupt has ended, see SqliteResultImpl::check_interrupt()
class ArrowFetchInterrupted : public std::runtime_error {
public:
  ArrowFetchInterrupted();
};

// The error of an Arrow fetch on a thread other than R's main thread
// that would bind the next parameter set, which only R's main thread can,
// see SqliteResultImpl::step_done(); not final
class ArrowFetchNeedsMainThread : public std::runtime_error {
public:
  ArrowFetchNeedsMainThread();
};

// The error of a call that finds the result in use by another one,
// see DbResult::Hold: on R's main thread, while another thread reads an Arrow
// stream of the result, or while a fetch or a bind runs, as for a handler;
// on another thread, while R's main thread or another thread uses it
class ResultInUse : public std::runtime_error {
public:
  explicit ResultInUse(const std::string& message)
      : std::runtime_error(message) {}
};

// DbResult --------------------------------------------------------------------

class DbResult : boost::noncopyable {
  DbConnectionPtr pConn_;
  // Who uses the result, see Hold and run_guarded() in DbResult.cpp:
  // so that two threads are never in it at once
  std::atomic<int> busy_;
  // Set by drop_r_share(), under `coercions_mutex_`
  bool r_dropped_;
  bool cleared_;
  // The values that the column types changed in the Arrow chunks
  // that a stream read on another thread, see add_thread_coercions()
  std::vector<ArrowCoercion> thread_coercions_;
  // For `thread_coercions_` and `r_dropped_`: the finalizer of the result
  // drops R's share while another thread may read a stream of it
  mutable std::mutex coercions_mutex_;
  // The Arrow streams that hold the result, see add_stream()
  int n_streams_;
  // Those of them that read the execution `streams_execution_`,
  // see must_read_arrow_params_first()
  int n_execution_streams_;
  int64_t streams_execution_;

protected:
  boost::scoped_ptr<DbResultImpl> impl;

protected:
  DbResult(const DbConnectionPtr& pConn);

public:
  // Virtual, because a DbResultPtr deletes a SqliteResult through a DbResult*
  virtual ~DbResult();

public:
  // The values of busy_
  enum BUSY_STATE {
    // Free
    BS_NONE,
    // Held by R's main thread, see Hold
    BS_HELD,
    // A fetch, a bind or reading the column info runs on R's main thread,
    // see run_guarded() in DbResult.cpp
    BS_GUARDED,
    // Held by another thread, which reads an Arrow stream of the result
    BS_THREAD
  };

  // Holds the result for the calling thread while it lives, or throws
  // ResultInUse if another thread holds it.
  // On R's main thread, it may nest in another Hold or in a fetch:
  // a handler of a warning that the call raises may use the result,
  // as fetches do, see run_guarded().
  // With `guard`, it marks the result busy as a fetch does,
  // and fails in a fetch: for a call that runs R code,
  // such as an allocation, whose finalizers must not clear the result.
  // Another thread holds it for each call of an Arrow stream,
  // see SqliteArrowStream.cpp, and never nests:
  // that thread calls the result only inside its Hold.
  class Hold : boost::noncopyable {
    DbResult& result_;
    int previous_;

  public:
    explicit Hold(DbResult& result, bool guard = false);
    ~Hold();
  };

  BUSY_STATE busy_state() const;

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
  // see DbConnection::add_stream();
  // `execution` is the one the stream reads, see executions()
  void add_stream(int64_t execution);
  void remove_stream(int64_t execution);

  bool complete() const;
  bool is_active() const;
  int64_t n_rows_fetched();
  int64_t n_rows_affected();

  void bind(const cpp11::list& params);
  // See SqliteResultImpl::bind_arrow()
  void bind_arrow(
    struct ArrowArrayStream* stream,
    const std::vector<int>& indexes
  );
  // Checks the number and the types of the parameters from the schema
  // of a stream, without reading its arrays,
  // and returns whether the stream must be read to its end before the bind,
  // see must_read_arrow_params_first()
  bool check_arrow_params(
    const struct ArrowSchema* schema,
    const std::vector<int>& indexes
  );
  // See SqliteResultImpl::fetch()
  cpp11::list fetch(int n_max, FetchWarnings& warnings);
  // The next Arrow chunk of at most `n_max` rows, all of them if negative,
  // kept until it is handed out, see SqliteResultImpl::fetch_arrow_chunk()
  void fetch_arrow_chunk(
    int64_t n_max,
    const std::vector<ArrowColumnType>* requested = NULL
  );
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
  // See SqliteResultImpl::serialized(); true once the result is cleared
  bool serialized() const;
  // For a stream read on another thread, inside its Hold:
  // keeps the values that the column types of a chunk changed,
  // whose warnings R's main thread raises later, see take_thread_coercions()
  void add_thread_coercions(std::vector<ArrowCoercion>& coercions);
  // On R's main thread: appends the values kept by add_thread_coercions()
  // to `out`, and forgets them
  void take_thread_coercions(std::vector<ArrowCoercion>& out);
  DbConnectionPtr connection() const;
  // See SqliteResultImpl::claim_arrow_fetch()
  void claim_arrow_fetch(const std::vector<ArrowColumnType>* requested = NULL);
  // See SqliteResultImpl::claim_arrow_kind()
  void claim_arrow_kind(ARROW_INTEGERS integers);
  // See SqliteResultImpl::check_arrow_request(), with the streams
  // of the current execution and the request `in_force` that they read with
  void check_arrow_request(
    const std::vector<ArrowColumnType>* requested,
    const std::vector<ArrowColumnType>* in_force
  );
  // For an Arrow stream of the result: claims it, see claim_arrow_fetch(),
  // with the types that `requested` requests unless NULL,
  // and reads the rest of an Arrow stream of parameters,
  // see SqliteParamSource::read_to_end()
  void prepare_arrow_stream(
    const std::vector<ArrowColumnType>* requested = NULL
  );
  // Fetches into a sink other than a data frame's, see SqliteRowSink.h,
  // without claiming the result for a kind of fetch.
  // For the tests only, see result_fetch_declining()
  void fetch_into(SqliteRowSink& sink);

  cpp11::list get_column_info();

private:
  bool must_read_arrow_params_first() const;
  void validate_params(const cpp11::list& params) const;
};

#endif  // __RDBI_DB_RESULT__
