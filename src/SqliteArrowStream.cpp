#include "pch.h"
#include "SqliteArrowStream.h"
#include "DbArrow.h"
#include <R_ext/Rdynload.h>
#include <R_ext/Visibility.h>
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
//   for a stream released during a callback, see stream_release(),
//   and for a call on a thread other than R's main thread, see refuse_thread();
// - EAGAIN for a chunk that the result keeps for the next get_next(),
//   as when its warning was made an error;
// - EBUSY for a call from a handler during another call.
// A failure with EIO, EINTR or EINVAL is final, see run_callback(),
// except for a call on another thread.
// A retry after EAGAIN goes on after the last chunk that a call returned:
// a consumer that drops the chunks it got before the failure,
// as nanoarrow's convert_array_stream() does, doesn't get them again.
//
// The callbacks call R, and SQLite on the connection that R uses,
// so they run on R's main thread only,
// inside the C code of the consumer, such as nanoarrow's conversion.
// A consumer that reads on a worker thread, as arrow's scanner or Acero do,
// gets an error there, and the stream reads on from R's main thread,
// see refuse_thread().
// A release() on another thread leaves the stream to R's main thread,
// see stream_release().

namespace {

// Set when R loads the package, on its main thread, see init_main_thread()
std::thread::id main_thread;

const char* const thread_error =
  "Can't read an Arrow stream of RSQLite on a thread "
  "other than R's main thread.";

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

// An error of the stream with its error code
class StreamError : public std::runtime_error {
public:
  StreamError(int code_, const std::string& message)
      : std::runtime_error(message), code(code_) {}
  const int code;
};

struct StreamState {
  // Dropped once the stream has ended or failed, see drop_result()
  DbResultPtr result;
  // The execution whose rows the stream reads
  const int64_t execution;
  const int64_t n_max;
  // The column types that each fetch requests, unless `has_requested` is false
  std::vector<ARROW_KIND> requested;
  bool has_requested;
  // Copied from the first chunk, see ensure_schema()
  nanoarrow::UniqueSchema schema;
  bool done;
  // Set while a callback runs, see run_callback()
  bool running;
  // Set by a release() while a callback runs, see stream_release()
  bool released;
  // The error code of a final failure, see run_callback()
  int failed;
  std::string last_error;

  StreamState(
    const DbResultPtr& result_,
    int64_t n_max_,
    const std::vector<ARROW_KIND>* requested_
  )
      : result(result_),
        execution(result_->executions()),
        n_max(n_max_),
        has_requested(requested_ != NULL),
        done(false),
        running(false),
        released(false),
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
  // and closes a disconnected connection unless another stream reads from it
  void drop_result() {
    if (result) {
      result->remove_stream(execution);
      result.reset();
    }
  }
};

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
  if (!coercions.empty()) {
    warn_coercions(state, result.get(), coercions, array, schema);
  }
  ArrowArrayMove(array.get(), out);
}

// Runs `body` for a callback: an error becomes the error of the stream,
// which the consumer reads with get_last_error().
// The callback always returns, as the Arrow C stream interface requires:
// an R condition that leaves the body by a jump arrives as a
// cpp11::unwind_exception, and its jump ends here once the C++ objects
// of the body are destroyed, see warn_coercions().
// A call of this stream from a handler of a warning that another of its calls
// raised is refused: it would hand out the chunks out of order.
// A fetch from the result by other means in such a handler isn't refused,
// such as fetch_arrow_chunk_warn() or a call of another stream:
// it gets the rows that follow the chunk whose warnings run,
// before this call hands out that chunk.
//
// A failure is final, except with EAGAIN or EBUSY:
// later calls fail with the same code and message,
// rather than end the stream as if its rows were complete,
// as the result is after a failed fetch.
// get_schema() still returns a schema read before.
//
// A release() from a handler during the body leaves the state to this call,
// which deletes it once the body has returned, see stream_release().
// A stream that has ended or failed drops its result, see drop_result().
template <typename F>
int run_callback(StreamState* state, F&& body) {
  if (state->running) {
    state->last_error =
      "Can't read an Arrow stream while one of its calls is running, "
      "as from a warning handler.";
    return EBUSY;
  }
  state->running = true;
  int code = EIO;
  try {
    body();
    code = NANOARROW_OK;
  } catch (const cpp11::unwind_exception&) {
    // Outside fetch_chunk() and warn_coercions(), which end the jumps of R
    state->last_error = condition_error;
  } catch (const StreamError& e) {
    state->last_error = e.what();
    code = e.code;
  } catch (const std::exception& e) {
    state->last_error = e.what();
  } catch (...) {
    state->last_error = "Unknown C++ error";
  }
  state->running = false;
  if (code != NANOARROW_OK && code != EAGAIN) {
    state->failed = code;
  }
  // The stream reads no more rows
  if (state->done || state->failed != NANOARROW_OK) {
    state->drop_result();
  }
  // The message goes with the state:
  // get_last_error() of a released stream returns a fixed one
  if (state->released) {
    delete state;
  }
  return code;
}

// For a stream released during one of its callbacks:
// a consumer such as nanoarrow's conversion may call it again
// without checking its release callback
const char* const released_error =
  "Can't read an Arrow stream after it has been released.";

bool on_main_thread() {
  return std::this_thread::get_id() == main_thread;
}

// Streams released on another thread, deleted on R's main thread,
// see stream_release() and release_deferred_arrow_streams()
std::mutex deferred_mutex;
std::vector<StreamState*> deferred_states;

// A call on another thread fails before it touches the state,
// which R's main thread may be using meanwhile:
// the failure isn't final, and get_last_error() on that thread
// returns the message, see stream_get_last_error().
// Calls on R's main thread first delete the streams released on another one.
bool refuse_thread() {
  if (!on_main_thread()) {
    return true;
  }
  release_deferred_arrow_streams();
  return false;
}

int stream_get_schema(
  struct ArrowArrayStream* stream,
  struct ArrowSchema* out
) {
  if (refuse_thread()) {
    return EINVAL;
  }
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return EINVAL;
  }
  return run_callback(state, [&] { get_schema_impl(state, out); });
}

int stream_get_next(struct ArrowArrayStream* stream, struct ArrowArray* out) {
  out->release = NULL;
  if (refuse_thread()) {
    return EINVAL;
  }
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return EINVAL;
  }
  return run_callback(state, [&] { get_next_impl(state, out); });
}

// On another thread, the only error is that of the thread
const char* stream_get_last_error(struct ArrowArrayStream* stream) {
  if (!on_main_thread()) {
    return thread_error;
  }
  StreamState* state = get_state(stream);
  if (state == NULL) {
    return released_error;
  }
  return state->last_error.c_str();
}

// During a callback, as from a handler of a warning that it raised,
// the callback goes on with the state and deletes it once it returns,
// see run_callback().
// The callback holds the result until then.
// On another thread, deleting the state would use the result
// while R's main thread may be using it, and could close the connection,
// which releases its R busy handler.
// The state waits for R's main thread instead,
// see release_deferred_arrow_streams():
// until then, the stream holds its result, with the statement
// unless R has cleared it, and the connection.
void stream_release(struct ArrowArrayStream* stream) {
  StreamState* state = get_state(stream);
  if (!on_main_thread()) {
    std::lock_guard<std::mutex> lock(deferred_mutex);
    deferred_states.push_back(state);
  } else if (state->running) {
    state->released = true;
  } else {
    delete state;
  }
  stream->private_data = NULL;
  stream->release = NULL;
  if (on_main_thread()) {
    release_deferred_arrow_streams();
  }
}

}  // namespace

// R loads the package on its main thread
[[cpp11::init]]
void init_main_thread(DllInfo* dll) {
  (void)dll;
  main_thread = std::this_thread::get_id();
}

// Called by the stream's callbacks on R's main thread, by the creation
// of a stream, by dbClearResult() and dbDisconnect(), and on unloading.
// A state whose callback is running further up on R's main thread
// is deleted once that callback returns, as in stream_release().
void release_deferred_arrow_streams() {
  std::vector<StreamState*> states;
  {
    std::lock_guard<std::mutex> lock(deferred_mutex);
    states.swap(deferred_states);
  }
  for (size_t i = 0; i < states.size(); ++i) {
    if (states[i]->running) {
      states[i]->released = true;
    } else {
      delete states[i];
    }
  }
}

// Before the code that deletes them goes away
extern "C" attribute_visible void R_unload_RSQLite(DllInfo* dll) {
  (void)dll;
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

// For the tests: calls the `callback` of the Arrow stream `stream`,
// "get_schema", "get_next" or "release", on a thread of its own,
// as arrow's scanner or Acero do, and returns its error code
// with the message of get_last_error() on that thread, NA without an error
[[cpp11::register]]
cpp11::list result_arrow_stream_on_thread(SEXP stream, std::string callback) {
  if (TYPEOF(stream) != EXTPTRSXP ||
      !Rf_inherits(stream, "nanoarrow_array_stream")) {
    cpp11::stop("`stream` must be a nanoarrow_array_stream.");
  }
  if (callback != "get_schema" && callback != "get_next" &&
      callback != "release") {
    cpp11::stop(
      "`callback` must be \"get_schema\", \"get_next\" or \"release\"."
    );
  }
  struct ArrowArrayStream* p =
    static_cast<struct ArrowArrayStream*>(R_ExternalPtrAddr(stream));
  if (p == NULL || p->release == NULL) {
    cpp11::stop("`stream` has been released.");
  }

  int code = NANOARROW_OK;
  std::string message;
  bool failed = false;
  // Only C and C++ on the thread, whose exceptions would end the process
  std::thread thread([&] {
    try {
      if (callback == "get_schema") {
        nanoarrow::UniqueSchema schema;
        code = p->get_schema(p, schema.get());
      } else if (callback == "get_next") {
        nanoarrow::UniqueArray array;
        code = p->get_next(p, array.get());
      } else {
        p->release(p);
      }
      if (code != NANOARROW_OK) {
        message = p->get_last_error(p);
      }
    } catch (...) {
      failed = true;
    }
  });
  thread.join();
  if (failed) {
    cpp11::stop("The call on another thread failed.");
  }

  cpp11::sexp message_sexp(
    code == NANOARROW_OK ? cpp11::sexp(Rf_ScalarString(NA_STRING))
                         : cpp11::sexp(cpp11::as_sexp(message))
  );
  using namespace cpp11::literals;
  return cpp11::writable::list(
    { "code"_nm = code, "message"_nm = message_sexp }
  );
}

// Claims the result for Arrow fetches first,
// so that a data frame fetch fails before the stream reads a row,
// and a request of types that the result refuses fails at once
void init_arrow_stream(
  struct ArrowArrayStream* stream,
  const DbResultPtr& result,
  const int64_t n_max,
  const std::vector<ARROW_KIND>* requested
) {
  release_deferred_arrow_streams();
  result->claim_arrow_fetch(requested);
  stream->private_data = new StreamState(result, n_max, requested);
  stream->get_schema = &stream_get_schema;
  stream->get_next = &stream_get_next;
  stream->get_last_error = &stream_get_last_error;
  stream->release = &stream_release;
}
