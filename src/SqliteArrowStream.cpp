#include "pch.h"
#include "SqliteArrowStream.h"
#include "DbArrow.h"
#include <cerrno>
#include <memory>
#include <stdexcept>
#include <string>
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
// The stream doesn't keep the result alive:
// once dbClearResult() or R's garbage collector has freed it,
// these calls fail with an error that says so too.
// The schema read before stays readable.
//
// The callbacks call R, so they run on R's main thread only,
// inside the C code of the consumer, such as nanoarrow's conversion.

namespace {

struct StreamState {
  std::weak_ptr<DbResult> result;
  // The execution whose rows the stream reads
  const int64_t execution;
  const int64_t n_max;
  // Copied from the first chunk, see ensure_schema()
  nanoarrow::UniqueSchema schema;
  bool done;
  // Set while a callback runs, see run_callback()
  bool running;
  std::string last_error;

  StreamState(const DbResultPtr& result_, int64_t n_max_)
      : result(result_),
        execution(result_->executions()),
        n_max(n_max_),
        done(false),
        running(false) {}
};

StreamState* get_state(struct ArrowArrayStream* stream) {
  return static_cast<StreamState*>(stream->private_data);
}

// The result, while the stream can read it,
// held until the callback returns
DbResultPtr checked_result(StreamState* state) {
  DbResultPtr result = state->result.lock();
  if (!result) {
    throw std::runtime_error(
      "Can't read an Arrow stream after its result has been cleared."
    );
  }
  if (result->executions() != state->execution) {
    throw std::runtime_error(
      "Can't read an Arrow stream after its result has been bound "
      "to new parameters."
    );
  }
  return result;
}

// The schema is copied from the first chunk, which stays with the result
void ensure_schema(StreamState* state, DbResult* result) {
  if (state->schema->release != NULL) {
    return;
  }
  result->fetch_arrow_chunk(state->n_max);
  check_arrow(
    ArrowSchemaDeepCopy(result->arrow_chunk_schema(), state->schema.get()),
    "Can't copy Arrow schema"
  );
}

void get_schema_impl(StreamState* state, struct ArrowSchema* out) {
  if (state->schema->release == NULL) {
    DbResultPtr result = checked_result(state);
    ensure_schema(state, result.get());
  }
  check_arrow(
    ArrowSchemaDeepCopy(state->schema.get(), out),
    "Can't copy Arrow schema"
  );
}

// Raises the warnings about the values that the column types changed
// in a chunk taken from `result`, see warn_coercions() in R.
// A warning made an error, as with options(warn = 2), a handler that exits,
// or a failure to raise the warnings hands the chunk back to the result
// for the next get_next(), as fetch_arrow_chunk_warn() in R does,
// with the values still to report: none once the warnings have started.
// Through no R API: the R error may still be unwinding.
void warn_coercions(
  StreamState* state,
  DbResult* result,
  std::vector<ArrowCoercion>& coercions,
  nanoarrow::UniqueArray& array,
  nanoarrow::UniqueSchema& schema
) {
  try {
    cpp11::sexp list(coercions_as_list(coercions));
    cpp11::function warn = cpp11::package("RSQLite")["warn_coercions"];
    std::vector<ArrowCoercion>().swap(coercions);
    warn(list);
  } catch (...) {
    try {
      result->keep_arrow_chunk(
        array.get(),
        schema.get(),
        coercions,
        state->execution
      );
    } catch (...) {
      // The chunk is released here, and the error goes on
    }
    throw;
  }
}

void get_next_impl(StreamState* state, struct ArrowArray* out) {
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

  result->fetch_arrow_chunk(state->n_max);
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
// An R condition that leaves the body by a jump,
// such as an interrupt or a warning made an error,
// arrives as a cpp11::unwind_exception.
// Its jump goes on once the C++ objects of the body are destroyed,
// as at cpp11's entry points, through the C code of the consumer.
// A call from a handler of a warning that another call raised is refused:
// it would hand out the chunks out of order.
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
  SEXP token = R_NilValue;
  try {
    body();
    code = NANOARROW_OK;
  } catch (const cpp11::unwind_exception& e) {
    token = e.token;
    state->last_error = "An R condition interrupted reading an Arrow stream.";
  } catch (const std::exception& e) {
    state->last_error = e.what();
  } catch (...) {
    state->last_error = "Unknown C++ error";
  }
  state->running = false;
  if (token != R_NilValue) {
    R_ContinueUnwind(token);
  }
  return code;
}

int stream_get_schema(
  struct ArrowArrayStream* stream,
  struct ArrowSchema* out
) {
  StreamState* state = get_state(stream);
  return run_callback(state, [&] { get_schema_impl(state, out); });
}

int stream_get_next(struct ArrowArrayStream* stream, struct ArrowArray* out) {
  out->release = NULL;
  StreamState* state = get_state(stream);
  return run_callback(state, [&] { get_next_impl(state, out); });
}

const char* stream_get_last_error(struct ArrowArrayStream* stream) {
  return get_state(stream)->last_error.c_str();
}

void stream_release(struct ArrowArrayStream* stream) {
  delete get_state(stream);
  stream->private_data = NULL;
  stream->release = NULL;
}

}  // namespace

// Claims the result for Arrow fetches first,
// so that a data frame fetch fails before the stream reads a row
void init_arrow_stream(
  struct ArrowArrayStream* stream,
  const DbResultPtr& result,
  const int64_t n_max
) {
  result->claim_arrow_fetch();
  stream->private_data = new StreamState(result, n_max);
  stream->get_schema = &stream_get_schema;
  stream->get_next = &stream_get_next;
  stream->get_last_error = &stream_get_last_error;
  stream->release = &stream_release;
}
