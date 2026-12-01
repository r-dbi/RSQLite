#include "pch.h"
#include "SqliteArrowStream.h"
#include "DbArrow.h"
#include "DbConnection.h"
#include "MainThread.h"
#include "sqlite3-cpp.h"
#include <R_ext/Rdynload.h>
#include <R_ext/Visibility.h>
#include <atomic>
#include <cerrno>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

// An Arrow array stream over the rows of a result:
// each get_next() hands out the next Arrow chunk of the result,
// as fetch_arrow_chunk_warn() in R does,
// with the same column types, warnings and errors.
// get_schema() reads the first chunk, which decides the types,
// and the result keeps it for the first get_next(),
// see SqliteResultImpl::fetch_arrow_chunk().
//
// The stream reads the execution of the result that is current
// when it is created, see SqliteResultImpl::executions():
// once the result is bound to new parameters,
// the next get_schema() or get_next() fails with an error that says so.
// Once dbClearResult() has cleared the result, they fail too:
// clearing finalizes the statement at once, see DbResult::drop_r_share().
// The schema read before stays readable.
//
// The stream holds a share of the result, see drop_result():
// R's garbage collector doesn't end it,
// when it frees the R objects of the result or its connection,
// and neither does dbDisconnect(), which leaves the connection open
// until the last stream drops its result, see DbConnection::add_stream().
// A stream drops its result once it has ended, failed or been released;
// the statement is finalized when no one holds the result anymore.
//
// Every callback returns, also when an R condition leaves R code by a jump,
// see warn_coercions() and run_callback().
// Its error code says what went wrong, see arrow_stream_error_codes():
// - EIO for an error of SQLite or another failure of the fetch;
// - EINTR for an interrupt of the fetch, which ends the result's execution:
//   every later Arrow fetch of the execution fails too,
//   as after the other failures of a fetch, see SqliteResultImpl::read_into();
// - EINVAL for a result that is cleared or bound to new parameters,
//   and for a stream released during a callback, see stream_release();
// - EAGAIN for a chunk that the result keeps for the next get_next(),
//   as when its warning was made an error;
// - EBUSY for a call during another call of the stream,
//   from a handler or on another thread,
//   and for a call that finds its result in use on another thread,
//   see DbResult::Hold.
// A failure with EIO, EINTR or EINVAL is final, see run_callback(),
// except for a call on another thread with an SQLite built without its mutexes.
// A retry after EAGAIN goes on after the last chunk that a call returned:
// a consumer that drops the chunks it got before the failure,
// as nanoarrow's convert_array_stream() does, doesn't get them again.
//
// The callbacks run inside the C code of the consumer,
// on R's main thread, as nanoarrow's conversion does,
// or on another thread, as arrow's scanner and Acero do while R goes on.
// There, they call no R at all, see run_callback():
// - The result is held for the whole call, see DbResult::Hold,
//   so that R's calls on it fail at once meanwhile with an error that names
//   the read on another thread, and so does a read that finds it in use.
// - The warnings about the values that the column types changed
//   are kept with the result, see get_next_impl(),
//   and R's main thread raises them later, as plain warnings:
//   the stream's next call there with the warnings of its chunk,
//   or before the next call of R on the result,
//   such as dbFetch(), dbBind(), dbHasCompleted() or dbClearResult(),
//   see flush_thread_warnings() in R.
//   They are lost if neither comes, as when R no longer holds the result.
// - Interrupts aren't checked, see SqliteResultImpl::check_interrupt(),
//   an R busy handler isn't called, so that a locked database fails the read
//   at once, see DbConnection::busy_callback_helper(),
//   and a parameter set whose values are R objects, as from dbBind(),
//   isn't bound there:
//   the call fails with EBUSY, and R's main thread reads on,
//   see SqliteResultImpl::step_done().
//   Those of an Arrow stream are bound, which the creation of the stream
//   reads to its end on R's main thread, see init_arrow_stream().
// - The share of the result that a stream drops there goes to R's main thread,
//   which drops it later, see drop_share():
//   the last share frees the statement and its R parameters,
//   and may close the connection, which releases its R busy handler.
// SQLite is called on the connection that R's main thread uses meanwhile,
// so the read needs SQLite's serialized mode, see check_thread_safe(),
// and steps hold the connection's mutex until their error is read,
// see SqliteResultImpl::step_run().

namespace {

// Set when R loads the package, on its main thread, see init_main_thread()
std::thread::id main_thread;

const char* const busy_error =
  "Can't read an Arrow stream while one of its calls is running, "
  "as from a warning handler or on another thread.";
const char* const thread_safe_error =
  "Can't read an Arrow stream on a thread other than R's main thread "
  "with an SQLite or a connection without its mutex.";

const char* const cleared_error =
  "Can't read an Arrow stream after its result has been cleared.";
const char* const rebound_error =
  "Can't read an Arrow stream after its result has been bound "
  "to new parameters.";
// An interrupt of the warnings, see warn_coercions_stream() in R
const char* const interrupted_error =
  "Raising the warnings of an Arrow chunk was interrupted.";
// Another R condition that leaves the stream's R code by a jump
const char* const condition_error =
  "An R condition stopped reading an Arrow stream.";

// An error of the stream with its error code,
// final unless the code is EAGAIN or EBUSY, or `final_` is false
class StreamError : public std::runtime_error {
public:
  StreamError(int code_, const std::string& message, bool final_ = true)
      : std::runtime_error(message), code(code_), final(final_) {}
  const int code;
  const bool final;
};

// The flags of a stream, see run_callback() and stream_release()
enum STREAM_FLAG { SF_RUNNING = 1, SF_RELEASED = 2 };

struct StreamState {
  // Dropped once the stream has ended or failed, see drop_result()
  DbResultPtr result;
  // The execution whose rows the stream reads
  const int64_t execution;
  const int64_t n_max;
  // The column types that each fetch requests, unless `has_requested` is false
  std::vector<ArrowColumnType> requested;
  bool has_requested;
  // Copied from the first chunk, see ensure_schema()
  nanoarrow::UniqueSchema schema;
  bool done;
  // SF_RUNNING while a callback runs, see run_callback(),
  // and SF_RELEASED once release() has been called, see stream_release()
  std::atomic<int> flags;
  // The error code of a final failure, see run_callback()
  int failed;
  std::string last_error;

  StreamState(
    const DbResultPtr& result_,
    int64_t n_max_,
    const std::vector<ArrowColumnType>* requested_
  )
      : result(result_),
        execution(result_->executions()),
        n_max(n_max_),
        has_requested(requested_ != NULL),
        done(false),
        flags(0),
        failed(NANOARROW_OK) {
    if (requested_ != NULL) {
      requested = *requested_;
    }
    result->add_stream(execution);
  }

  ~StreamState() {
    drop_result();
  }

  // Finalizes the statement unless R or another stream still holds the result,
  // and closes a disconnected connection unless another stream reads from it.
  // On R's main thread only, see drop_share().
  void drop_result() {
    if (result) {
      result->remove_stream(execution);
      result.reset();
    }
  }
};

// The shares of results that streams dropped on another thread,
// with the executions they read, for R's main thread,
// see release_deferred_arrow_streams()
struct DeferredShare {
  DbResultPtr result;
  int64_t execution;
};
std::mutex deferred_mutex;
std::vector<DeferredShare> deferred_shares;

// Drops the stream's share of its result on R's main thread,
// or hands it to R's main thread from another one.
// Throws nothing, as release() can't:
// returns false if the share couldn't be handed over,
// as when memory runs out, and the stream keeps it then.
bool drop_share(StreamState* state) noexcept {
  if (on_main_thread()) {
    state->drop_result();
    return true;
  }
  if (!state->result) {
    return true;
  }
  try {
    DeferredShare share = { DbResultPtr(), state->execution };
    std::lock_guard<std::mutex> lock(deferred_mutex);
    deferred_shares.push_back(share);
    deferred_shares.back().result.swap(state->result);
    return true;
  } catch (...) {
    return false;
  }
}

// Deletes a stream that has been released, after a callback or by release(),
// see run_callback(): on another thread, it hands its share to R's main thread.
// A stream whose share couldn't be handed over is leaked with it,
// rather than drop it on that thread.
void dispose(StreamState* state) noexcept {
  if (drop_share(state)) {
    delete state;
  }
}

// The stream of the last call on this thread that run_callback() refused
// because another call ran, for get_last_error(), which can't use the message
// of the state that the other call may be writing
thread_local const StreamState* refused_state = NULL;

StreamState* get_state(struct ArrowArrayStream* stream) {
  return static_cast<StreamState*>(stream->private_data);
}

// The result, while the stream can read it,
// held until the callback returns, also if the stream drops it meanwhile
DbResultPtr checked_result(StreamState* state) {
  DbResultPtr result = state->result;
  if (!result || result->cleared()) {
    throw StreamError(EINVAL, cleared_error);
  }
  if (result->executions() != state->execution) {
    throw StreamError(EINVAL, rebound_error);
  }
  return result;
}

// Fetches the next chunk into the result.
// An R condition that leaves the fetch by a jump ends the execution,
// see SqliteResultImpl::read_into(): the jump ends here, see run_callback().
void fetch_chunk(StreamState* state, DbResult* result) {
  try {
    result->fetch_arrow_chunk(
      state->n_max,
      state->has_requested ? &state->requested : NULL
    );
  } catch (const ArrowFetchInterrupted& e) {
    throw StreamError(EINTR, e.what());
  } catch (const ArrowFetchNeedsMainThread& e) {
    throw StreamError(EBUSY, e.what());
  } catch (const cpp11::unwind_exception&) {
    // Such as an R error of a busy handler
    throw StreamError(EIO, condition_error);
  }
}

// The schema is copied from the first chunk, which stays with the result
void ensure_schema(StreamState* state, DbResult* result) {
  if (state->schema->release != NULL) {
    return;
  }
  fetch_chunk(state, result);
  check_arrow(
    ArrowSchemaDeepCopy(result->arrow_chunk_schema(), state->schema.get()),
    "Can't copy Arrow schema"
  );
}

// A failed stream keeps the schema read before, see run_callback()
void get_schema_impl(StreamState* state, struct ArrowSchema* out) {
  if (state->failed != NANOARROW_OK && state->schema->release == NULL) {
    throw StreamError(state->failed, state->last_error);
  }
  if (state->schema->release == NULL) {
    DbResultPtr result = checked_result(state);
    ensure_schema(state, result.get());
  }
  check_arrow(
    ArrowSchemaDeepCopy(state->schema.get(), out),
    "Can't copy Arrow schema"
  );
}

// A message from warn_coercions_stream() in R:
// NA for an interrupt, which has no message
std::string condition_message(SEXP value) {
  if (TYPEOF(value) != STRSXP || Rf_xlength(value) != 1) {
    return condition_error;
  }
  if (STRING_ELT(value, 0) == NA_STRING) {
    return interrupted_error;
  }
  return cpp11::as_cpp<std::string>(value);
}

// The message of the last condition that warn_coercions_stream() in R
// saved in `conditions` before a jump left it, or a fixed one.
// Through cpp11, so that an R error ends in the catch.
std::string saved_condition_message(SEXP conditions) {
  try {
    if (conditions != R_NilValue) {
      cpp11::environment env(conditions);
      // Through SEXP: the proxy's conversion to cpp11::sexp is empty
      SEXP value = env["message"];
      return condition_message(value);
    }
  } catch (...) {
    // The fixed message below
  }
  return condition_error;
}

// Raises the warnings about the values that the column types changed
// in a chunk taken from `result`, see warn_coercions_stream() in R.
// It returns the message of an error or interrupt that stopped them,
// as from a warning made an error with options(warn = 2).
// A jump that leaves it, as by a handler further out that exits,
// arrives as a cpp11::unwind_exception, and ends here:
// the callback returns, see run_callback().
// A jump to the top level, as by an unhandled error of a handler further out,
// ends here too, after R has reported the error:
// the consumer then reports the failure of the callback as well.
// Either way, the callback fails with the message of the condition.
// The chunk goes back to the result for the next get_next(),
// as fetch_arrow_chunk_warn() in R does, with the values still to report:
// none once the warnings have started.
// The failure is final only if the chunk can't go back,
// as when a handler has cleared the result or bound it to new parameters.
void warn_coercions(
  StreamState* state,
  DbResult* result,
  std::vector<ArrowCoercion>& coercions,
  nanoarrow::UniqueArray& array,
  nanoarrow::UniqueSchema& schema
) {
  cpp11::sexp conditions;
  std::string message;
  try {
    cpp11::sexp list(coercions_as_list(coercions));
    conditions = cpp11::package("base")["new.env"]();
    cpp11::function warn = cpp11::package("RSQLite")["warn_coercions_stream"];
    std::vector<ArrowCoercion>().swap(coercions);
    cpp11::sexp stopped(warn(list, conditions));
    if (stopped == R_NilValue) {
      return;
    }
    message = condition_message(stopped);
  } catch (const cpp11::unwind_exception&) {
    message = saved_condition_message(conditions);
  } catch (const std::exception& e) {
    message = e.what();
  } catch (...) {
    message = "Unknown C++ error";
  }

  // A result that a handler cleared takes no chunk back;
  // the chunks are released here
  if (result->cleared()) {
    throw StreamError(EINVAL, cleared_error);
  }
  if (result->executions() != state->execution) {
    throw StreamError(EINVAL, rebound_error);
  }
  bool kept = false;
  try {
    result->keep_arrow_chunk(
      array.get(),
      schema.get(),
      coercions,
      state->execution
    );
    kept = true;
  } catch (...) {
    // The chunk is released here, and the failure is final
  }
  throw StreamError(kept ? EAGAIN : EIO, message);
}

// Raises the warnings of `coercions` from release(), on R's main thread,
// see warn_coercions_stream() in R.
// An error or a jump that stops them ends here, and the rest is lost,
// as release() must return and can't fail.
void raise_orphan_warnings(std::vector<ArrowCoercion>& coercions) noexcept {
  if (coercions.empty()) {
    return;
  }
  try {
    cpp11::sexp list(coercions_as_list(coercions));
    std::vector<ArrowCoercion>().swap(coercions);
    cpp11::sexp conditions(cpp11::package("base")["new.env"]());
    cpp11::function warn = cpp11::package("RSQLite")["warn_coercions_stream"];
    warn(list, conditions);
  } catch (...) {
  }
}

void get_next_impl(StreamState* state, struct ArrowArray* out) {
  if (state->failed != NANOARROW_OK) {
    throw StreamError(state->failed, state->last_error);
  }
  if (state->done) {
    return;
  }
  DbResultPtr result = checked_result(state);
  ensure_schema(state, result.get());
  // A chunk kept by the result counts as not complete
  if (result->complete()) {
    state->done = true;
    return;
  }

  fetch_chunk(state, result.get());
  // Taken from the result before R allocates, as result_fetch_arrow_chunk()
  // does, and owned here until it moves to `out` or back to the result
  nanoarrow::UniqueArray array;
  nanoarrow::UniqueSchema schema;
  std::vector<ArrowCoercion> coercions;
  result->take_arrow_chunk(array.get(), schema.get(), coercions);
  // A result without rows ends the stream with no chunk:
  // only the chunk that ensure_schema() keeps for it can be empty
  if (array->length == 0 && result->complete()) {
    state->done = true;
    return;
  }
  if (!on_main_thread()) {
    // Raised by R's main thread later, see the top of this file
    if (!coercions.empty()) {
      result->add_thread_coercions(coercions);
    }
  } else {
    // Those of chunks read on another thread come first
    std::vector<ArrowCoercion> all;
    result->take_thread_coercions(all);
    if (!all.empty()) {
      all.insert(all.end(), coercions.begin(), coercions.end());
      coercions.swap(all);
    }
    if (!coercions.empty()) {
      warn_coercions(state, result.get(), coercions, array, schema);
    }
  }
  ArrowArrayMove(array.get(), out);
}

// SQLite is called on the connection that R's main thread may use meanwhile,
// as for other results: this needs SQLite's serialized mode,
// which the bundled SQLite is built with,
// on a connection opened without SQLITE_OPEN_NOMUTEX,
// see SqliteResultImpl::serialized().
// Without it, a read on another thread fails, but not for good:
// R's main thread can read on.
void check_thread_safe(const DbResult& result) {
  if (!on_main_thread() && !result.serialized()) {
    throw StreamError(EINVAL, thread_safe_error, false);
  }
}

// Runs `body` for a callback: an error becomes the error of the stream,
// which the consumer reads with get_last_error().
// The callback always returns, as the Arrow C stream interface requires:
// an R condition that leaves the body by a jump arrives as a
// cpp11::unwind_exception, and its jump ends here once the C++ objects
// of the body are destroyed, see warn_coercions().
// A call of this stream during another of its calls is refused,
// from a handler of a warning that the other call raised,
// where it would hand out the chunks out of order,
// or on another thread, which the flags tell atomically.
// A fetch from the result by other means in such a handler isn't refused,
// such as fetch_arrow_chunk_warn() or a call of another stream:
// it gets the rows that follow the chunk whose warnings run,
// before this call hands out that chunk.
// The body runs with the result held, see DbResult::Hold:
// on another thread, it fails at once while R's main thread uses the result,
// and R's main thread fails at once while it runs there.
//
// A failure is final, except with EAGAIN or EBUSY:
// later calls fail with the same code and message,
// rather than end the stream as if its rows were complete,
// as the result is after a failed fetch.
// get_schema() still returns a schema read before.
//
// A release() during the body, from a handler or on another thread,
// leaves the state to this call,
// which deletes it once the body has returned, see stream_release().
// A stream that has ended or failed drops its result, see drop_share().
template <typename F>
int run_callback(StreamState* state, F&& body) {
  int flags = 0;
  if (!state->flags.compare_exchange_strong(flags, SF_RUNNING)) {
    refused_state = state;
    return EBUSY;
  }
  refused_state = NULL;
  int code = EIO;
  bool final = true;
  try {
    // A share, which the Hold needs while it lives
    DbResultPtr held = state->result;
    std::unique_ptr<DbResult::Hold> hold;
    if (held) {
      hold.reset(new DbResult::Hold(*held));
      check_thread_safe(*held);
    }
    body();
    code = NANOARROW_OK;
  } catch (const cpp11::unwind_exception&) {
    // Outside fetch_chunk() and warn_coercions(), which end the jumps of R
    state->last_error = condition_error;
  } catch (const StreamError& e) {
    state->last_error = e.what();
    code = e.code;
    final = e.final;
  } catch (const ResultInUse& e) {
    state->last_error = e.what();
    code = EBUSY;
  } catch (const std::exception& e) {
    state->last_error = e.what();
  } catch (...) {
    state->last_error = "Unknown C++ error";
  }
  if (final && code != NANOARROW_OK && code != EAGAIN && code != EBUSY) {
    state->failed = code;
  }
  // The stream reads no more rows
  if (state->done || state->failed != NANOARROW_OK) {
    drop_share(state);
  }
  // The message goes with the state:
  // get_last_error() of a released stream returns a fixed one
  if (state->flags.fetch_and(~SF_RUNNING) & SF_RELEASED) {
    dispose(state);
  }
  return code;
}

// For a stream released during one of its callbacks:
// a consumer such as nanoarrow's conversion may call it again
// without checking its release callback
const char* const released_error =
  "Can't read an Arrow stream after it has been released.";

int stream_get_schema(
  struct ArrowArrayStream* stream,
  struct ArrowSchema* out
) {
  if (on_main_thread()) {
    release_deferred_arrow_streams();
  }
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return EINVAL;
  }
  return run_callback(state, [&] { get_schema_impl(state, out); });
}

int stream_get_next(struct ArrowArrayStream* stream, struct ArrowArray* out) {
  out->release = NULL;
  if (on_main_thread()) {
    release_deferred_arrow_streams();
  }
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return EINVAL;
  }
  return run_callback(state, [&] { get_next_impl(state, out); });
}

const char* stream_get_last_error(struct ArrowArrayStream* stream) {
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return released_error;
  }
  if (state == refused_state) {
    return busy_error;
  }
  return state->last_error.c_str();
}

// During a callback, from a handler of a warning that it raised
// or on another thread, the callback goes on with the state
// and deletes it once it returns, see run_callback().
// A release() that races the start of a call on another thread isn't caught:
// the Arrow C stream interface forbids concurrent calls of one stream.
// The callback holds the result until then.
// On another thread, the stream's share of its result goes to R's main thread,
// see drop_share().
//
// On R's main thread, outside a callback of the stream,
// release() also raises the warnings that the connection of its result keeps
// for results that R no longer holds, see raise_orphan_warnings().
void stream_release(struct ArrowArrayStream* stream) {
  StreamState* state = get_state(stream);
  stream->private_data = NULL;
  stream->release = NULL;
  const bool main = on_main_thread();
  const bool running = state->flags.fetch_or(SF_RELEASED) & SF_RUNNING;
  std::vector<ArrowCoercion> orphans;
  if (main && !running && state->result && !busy_handler_running()) {
    try {
      state->result->connection()->take_orphan_coercions(orphans);
    } catch (...) {}
  }
  if (!running) {
    dispose(state);
  }
  if (main) {
    release_deferred_arrow_streams(running ? NULL : &orphans);
    raise_orphan_warnings(orphans);
  }
}

}  // namespace

// R loads the package on its main thread
[[cpp11::init]]
void init_main_thread(DllInfo* dll) {
  (void)dll;
  main_thread = std::this_thread::get_id();
}

bool on_main_thread() {
  return std::this_thread::get_id() == main_thread;
}

// Called by the stream's callbacks on R's main thread, by the creation
// of a stream, by R's calls on a result, see flush_thread_warnings() in R,
// by dbSendQuery(), dbClearResult() and dbDisconnect(),
// by the finalizer of a result, and on unloading.
// Until then, a share dropped on another thread keeps its statement,
// and with it a read lock, unless the stream has ended.
// Drops each share as drop_result() does,
// but not while an R busy handler runs, inside a call of SQLite,
// which the drop could change the connection of: the next call drops them.
// With `orphans`, it takes the warnings that the connections of these results
// keep, see DbConnection::add_orphan_coercions(), for stream_release().
void release_deferred_arrow_streams(std::vector<ArrowCoercion>* orphans) {
  if (busy_handler_running()) {
    return;
  }
  std::vector<DeferredShare> shares;
  {
    std::lock_guard<std::mutex> lock(deferred_mutex);
    shares.swap(deferred_shares);
  }
  for (size_t i = 0; i < shares.size(); ++i) {
    if (orphans != NULL) {
      try {
        shares[i].result->connection()->take_orphan_coercions(*orphans);
      } catch (...) {}
    }
    shares[i].result->remove_stream(shares[i].execution);
    shares[i].result.reset();
  }
}

// For the tests: the shares that streams dropped on another thread
// and that R's main thread hasn't dropped yet
[[cpp11::register]]
int result_deferred_shares() {
  std::lock_guard<std::mutex> lock(deferred_mutex);
  return static_cast<int>(deferred_shares.size());
}

// Before the code that deletes them goes away
extern "C" attribute_visible void R_unload_RSQLite(DllInfo* dll) {
  (void)dll;
  join_stream_thread_for_tests();
  release_deferred_arrow_streams();
}

// The error codes of the stream's callbacks, which differ between systems,
// for the tests
[[cpp11::register]]
cpp11::integers arrow_stream_error_codes() {
  using namespace cpp11::literals;
  return cpp11::writable::integers(
    { "EIO"_nm = EIO,
      "EINTR"_nm = EINTR,
      "EINVAL"_nm = EINVAL,
      "EAGAIN"_nm = EAGAIN,
      "EBUSY"_nm = EBUSY }
  );
}

// Claims the result for Arrow fetches first,
// so that a data frame fetch fails before the stream reads a row,
// as does a request of types that the result refuses,
// and reads the rest of an Arrow stream of parameters,
// so that another thread can bind them, see DbResult::prepare_arrow_stream()
void init_arrow_stream(
  struct ArrowArrayStream* stream,
  const DbResultPtr& result,
  const int64_t n_max,
  const std::vector<ArrowColumnType>* requested
) {
  release_deferred_arrow_streams();
  result->prepare_arrow_stream(requested);
  // No R runs here, see DbResult::Hold
  DbResult::Hold hold(*result, true);
  stream->private_data = new StreamState(result, n_max, requested);
  stream->get_schema = &stream_get_schema;
  stream->get_next = &stream_get_next;
  stream->get_last_error = &stream_get_last_error;
  stream->release = &stream_release;
}
