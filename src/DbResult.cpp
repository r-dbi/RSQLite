#include "pch.h"
#include "DbResult.h"
#include "DbConnection.h"
#include "DbResultImpl.h"
#include "MainThread.h"
#include <atomic>
#include <exception>
#include <stdexcept>
#include <type_traits>

namespace {

const char* const thread_busy_error =
  "Can't use a result while another thread reads an Arrow stream of it. "
  "Try again once the read has returned.";
const char* const fetch_busy_error =
  "Can't fetch from or bind to a result, or read its column info, "
  "while one of its fetches or binds is running, "
  "as from a warning or busy handler.";
const char* const main_busy_error =
  "Can't read an Arrow stream on another thread while its result is in use.";

// Marks a result busy while one of its fetches or binds runs on R's main
// thread, or while its column info reads the first row.
// R code can run meanwhile, a handler of a warning raised by the fetch or a
// busy handler, and must not use the statement under it:
// clearing the result would free the statement that the fetch goes on with,
// and a step or a bind would free the values that the fetch is reading.
// The mark is taken by an atomic exchange, so that it also keeps out
// another thread that reads an Arrow stream of the result:
// such a call fails at once, as R's calls do while that thread holds the
// result, see DbResult::Hold.
// R_ExecWithCleanup() restores the mark when the body returns, and also when
// an R error leaves the body by a longjmp instead of through cpp11,
// such as a failed allocation in R's API.
// In a bind or in reading the column info, such a longjmp still skips
// the C++ destructors of the body, and can leave the statement in the middle
// of a step; a fetch turns it into a C++ exception with
// cpp11::unwind_protect() and completes the result.
// C++ exceptions are caught inside the body and rethrown after
// R_ExecWithCleanup() has returned, so that none crosses R's C frames.
// On another thread, which calls no R, the body runs as it is:
// the stream that runs it holds the result, see SqliteArrowStream.cpp.
struct GuardedCall {
  void (*run)(void*);
  void* body;
  std::exception_ptr error;
  std::atomic<int>* busy;
  int previous;
};

SEXP guarded_body(void* data) {
  GuardedCall* call = static_cast<GuardedCall*>(data);
  try {
    call->run(call->body);
  } catch (...) {
    call->error = std::current_exception();
  }
  return R_NilValue;
}

void guarded_cleanup(void* data) {
  GuardedCall* call = static_cast<GuardedCall*>(data);
  call->busy->store(call->previous);
}

template <typename F>
void run_guarded(std::atomic<int>& busy, F&& body) {
  if (!on_main_thread()) {
    if (busy.load() != DbResult::BS_THREAD) {
      throw std::logic_error("A result is used on another thread unheld.");
    }
    body();
    return;
  }
  int previous = busy.load();
  while (true) {
    if (previous == DbResult::BS_THREAD) {
      throw ResultInUse(thread_busy_error);
    }
    if (previous == DbResult::BS_GUARDED) {
      throw ResultInUse(fetch_busy_error);
    }
    if (busy.compare_exchange_weak(previous, DbResult::BS_GUARDED)) {
      break;
    }
  }
  typedef typename std::remove_reference<F>::type Body;
  GuardedCall call = { [](void* f) { (*static_cast<Body*>(f))(); },
                       &body,
                       std::exception_ptr(),
                       &busy,
                       previous };
  R_ExecWithCleanup(guarded_body, &call, guarded_cleanup, &call);
  if (call.error) {
    std::rethrow_exception(call.error);
  }
}

}  // namespace

DbResult::Hold::Hold(DbResult& result, const bool guard)
    : result_(result), previous_(BS_NONE) {
  if (!on_main_thread()) {
    int expected = BS_NONE;
    if (!result_.busy_.compare_exchange_strong(expected, BS_THREAD)) {
      throw ResultInUse(main_busy_error);
    }
    return;
  }
  int previous = result_.busy_.load();
  while (true) {
    if (previous == BS_THREAD) {
      throw ResultInUse(thread_busy_error);
    }
    if (previous == BS_GUARDED) {
      if (guard) {
        throw ResultInUse(fetch_busy_error);
      }
      break;
    }
    if (previous == BS_HELD && !guard) {
      break;
    }
    if (result_.busy_
          .compare_exchange_weak(previous, guard ? BS_GUARDED : BS_HELD)) {
      break;
    }
  }
  previous_ = previous;
}

DbResult::Hold::~Hold() {
  result_.busy_.store(previous_);
}

// Construction ////////////////////////////////////////////////////////////////

DbResult::DbResult(const DbConnectionPtr& pConn)
    : pConn_(pConn),
      busy_(BS_NONE),
      r_dropped_(false),
      cleared_(false),
      n_streams_(0),
      n_execution_streams_(0),
      streams_execution_(-1) {
  pConn_->check_connection();

  // subclass constructor can throw, the destructor will remove the
  // current result set
  pConn_->set_current_result(this);
}

DbResult::~DbResult() {
  if (r_dropped_) {
    pConn_->add_dropped_result(-1);
  }
  try {
    if (is_active()) {
      pConn_->reset_current_result(this);
    }
  } catch (...) {}
}

// Publics /////////////////////////////////////////////////////////////////////

bool DbResult::complete() const {
  return (impl == NULL) || impl->complete();
}

bool DbResult::is_active() const {
  return pConn_->is_current_result(this);
}

DbResult::BUSY_STATE DbResult::busy_state() const {
  return static_cast<BUSY_STATE>(busy_.load());
}

void DbResult::drop_r_share(const bool cleared) {
  bool dropped;
  {
    std::lock_guard<std::mutex> lock(coercions_mutex_);
    dropped = r_dropped_;
    if (!dropped) {
      r_dropped_ = true;
      // No R call on the result raises them anymore
      pConn_->orphan_queue()->add(thread_coercions_);
    }
  }
  if (!dropped) {
    pConn_->add_dropped_result(1);
  }
  if (cleared && !cleared_) {
    cleared_ = true;
    // Finalizes the statement now, ending its read,
    // also while a stream holds the result, which reads no more rows:
    // the stream checks cleared() before it uses the result again.
    // Not while a fetch or bind runs, see result_release().
    impl.reset();
    // A disconnected connection needn't stay open for the streams
    while (n_streams_ > 0) {
      remove_stream(streams_execution_);
    }
  }
}

bool DbResult::cleared() const {
  return cleared_;
}

// Executions only grow:
// the streams of an earlier one no longer count for the current one
void DbResult::add_stream(const int64_t execution) {
  ++n_streams_;
  if (execution != streams_execution_) {
    streams_execution_ = execution;
    n_execution_streams_ = 0;
  }
  ++n_execution_streams_;
  pConn_->add_stream();
}

// Once for each add_stream(), or none after the result was cleared
void DbResult::remove_stream(const int64_t execution) {
  if (n_streams_ > 0) {
    --n_streams_;
    if (execution == streams_execution_ && n_execution_streams_ > 0) {
      --n_execution_streams_;
    }
    pConn_->remove_stream();
  }
}

int64_t DbResult::n_rows_fetched() {
  return impl->n_rows_fetched();
}

int64_t DbResult::n_rows_affected() {
  return impl->n_rows_affected();
}

void DbResult::bind(const cpp11::list& params) {
  run_guarded(busy_, [&] {
    validate_params(params);
    impl->bind(params);
  });
}

void DbResult::bind_arrow(
  struct ArrowArrayStream* stream,
  const std::vector<int>& indexes
) {
  run_guarded(busy_, [&] { impl->bind_arrow(stream, indexes); });
}

bool DbResult::check_arrow_params(
  const struct ArrowSchema* schema,
  const std::vector<int>& indexes
) {
  bool read_first = false;
  run_guarded(busy_, [&] {
    impl->check_arrow_params(schema, indexes);
    read_first = must_read_arrow_params_first();
  });
  return read_first;
}

// A stream that reads the connection of this result,
// lazily as the rows are bound, would see the rows that the statement writes:
// an INSERT into the table that it reads could read its own rows
// and never end.
// Who made the stream doesn't matter, as it may wrap a stream of RSQLite,
// so the rule looks at the connection and at this result:
// - another statement of the connection that is in the middle of reading
//   its rows may be what the stream reads;
//   any open result counts, also one the stream doesn't read;
// - an Arrow stream of the current execution of this result,
//   one that hasn't ended, failed or been released,
//   would fail once the bind starts a new execution,
//   also with the statement of this result done;
//   a stream of an earlier execution reads no more and doesn't count.
// Other streams, of other connections or other producers,
// are read as the rows are bound,
// also after a bind of this result whose rows weren't all read.
// A lazy producer that fetches from this result itself fails
// on the busy guard of the bind instead,
// and statements that a stream starts on the connection only during the bind
// aren't seen.
bool DbResult::must_read_arrow_params_first() const {
  return (n_execution_streams_ > 0 &&
          streams_execution_ == impl->executions()) ||
         impl->other_statement_reading();
}

cpp11::list DbResult::fetch(const int n_max, FetchWarnings& warnings) {
  cpp11::list out;
  run_guarded(busy_, [&] {
    if (!is_active()) {
      cpp11::stop("Inactive result set");
    }
    out = impl->fetch(n_max, warnings);
  });
  return out;
}

void DbResult::fetch_arrow_chunk(
  const int64_t n_max,
  const std::vector<ArrowColumnType>* requested
) {
  run_guarded(busy_, [&] {
    // A C++ exception, as on another thread
    if (!is_active()) {
      throw std::runtime_error("Inactive result set");
    }
    impl->fetch_arrow_chunk(n_max, requested);
  });
}

const struct ArrowSchema* DbResult::arrow_chunk_schema() const {
  return impl->arrow_chunk_schema();
}

void DbResult::take_arrow_chunk(
  struct ArrowArray* array,
  struct ArrowSchema* schema,
  std::vector<ArrowCoercion>& coercions
) {
  impl->take_arrow_chunk(array, schema, coercions);
}

// Calls no R API, so that it can run while an R error unwinds,
// see result_fetch_arrow_chunk().
// Not while a fetch runs, which may be adding a chunk,
// nor while another thread holds the result,
// nor once the result is cleared, as by a finalizer that R runs meanwhile:
// the chunk stays with its owner then, which releases it.
void DbResult::keep_arrow_chunk(
  struct ArrowArray* array,
  struct ArrowSchema* schema,
  std::vector<ArrowCoercion>& coercions,
  const int64_t execution
) {
  const int busy = busy_.load();
  if (busy != BS_GUARDED && busy != BS_THREAD && impl) {
    impl->keep_arrow_chunk(array, schema, coercions, execution);
  }
}

// Kept by the connection once R no longer holds the result,
// as after dbGetQueryArrow(): no R call on the result would raise them.
void DbResult::add_thread_coercions(std::vector<ArrowCoercion>& coercions) {
  std::lock_guard<std::mutex> lock(coercions_mutex_);
  if (r_dropped_) {
    pConn_->orphan_queue()->add(coercions);
    return;
  }
  thread_coercions_
    .insert(thread_coercions_.end(), coercions.begin(), coercions.end());
  coercions.clear();
}

// Also those that the connection keeps, see DbConnection::orphan_queue(),
// as R's calls on any result of the connection raise them
void DbResult::take_thread_coercions(std::vector<ArrowCoercion>& out) {
  Hold hold(*this);
  {
    std::lock_guard<std::mutex> lock(coercions_mutex_);
    out.insert(out.end(), thread_coercions_.begin(), thread_coercions_.end());
    thread_coercions_.clear();
  }
  pConn_->orphan_queue()->take(out);
}

DbConnectionPtr DbResult::connection() const {
  return pConn_;
}

int64_t DbResult::executions() const {
  return impl->executions();
}

bool DbResult::serialized() const {
  return !impl || impl->serialized();
}

void DbResult::claim_arrow_fetch(
  const std::vector<ArrowColumnType>* requested
) {
  run_guarded(busy_, [&] { impl->claim_arrow_fetch(requested); });
}

void DbResult::claim_arrow_kind(const ARROW_INTEGERS integers) {
  run_guarded(busy_, [&] { impl->claim_arrow_kind(integers); });
}

void DbResult::check_arrow_request(
  const std::vector<ArrowColumnType>* requested,
  const std::vector<ArrowColumnType>* in_force
) {
  run_guarded(busy_, [&] {
    const bool streams =
      n_execution_streams_ > 0 && streams_execution_ == impl->executions();
    impl->check_arrow_request(requested, streams ? in_force : NULL, streams);
  });
}

void DbResult::prepare_arrow_stream(
  const std::vector<ArrowColumnType>* requested
) {
  run_guarded(busy_, [&] {
    impl->claim_arrow_fetch(requested);
    impl->read_params_to_end();
  });
}

void DbResult::fetch_into(SqliteRowSink& sink) {
  run_guarded(busy_, [&] {
    if (!is_active()) {
      cpp11::stop("Inactive result set");
    }
    impl->fetch_into(sink);
  });
}

cpp11::list DbResult::get_column_info() {
  cpp11::writable::list out;
  run_guarded(busy_, [&] { out = impl->get_column_info(); });

  out.attr("row.names") = cpp11::integers({ NA_INTEGER, -Rf_length(out[0]) });
  out.attr("class") = "data.frame";

  return out;
}

void DbResult::close() {
  // Called from destructor
  if (impl) {
    impl->close();
  }
}

// Privates ///////////////////////////////////////////////////////////////////

void DbResult::validate_params(const cpp11::list& params) const {
  if (params.size() != 0) {
    SEXP first_col = cpp11::as_sexp(params[0]);
    int n = Rf_length(first_col);

    for (int j = 1; j < params.size(); ++j) {
      SEXP col = cpp11::as_sexp(params[j]);
      if (Rf_length(col) != n) {
        cpp11::stop("Parameter %i does not have length %d.", j + 1, n);
      }
    }
  }
}
