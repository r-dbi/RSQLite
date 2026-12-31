#include "pch.h"
#include "RSQLite_types.h"
#include "DbArrow.h"
#include "SqliteArrowStream.h"
#include "SqliteError.h"
#include "SqliteParamSource.h"
#include "SqliteRowSink.h"
#include "MainThread.h"
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <stdexcept>
#include <thread>
#include "nanoarrow/nanoarrow.h"
#include "nanoarrow/nanoarrow.hpp"

// #include "DbResult.h"

// An integer while it fits, a double beyond INT_MAX, where R integers end
static SEXP row_count_as_sexp(int64_t n) {
  if (n <= INT_MAX) {
    return cpp11::as_sexp(static_cast<int>(n));
  }
  return cpp11::as_sexp(static_cast<double>(n));
}

// Looked up on every call rather than cached in a static,
// so that a reloaded namespace is honored; this only runs on errors.
void signal_sqlite_error(const std::string& message, int extended_code) {
  cpp11::function signal = cpp11::package("RSQLite")["signal_sqlite_error"];
  signal(message, extended_code);

  // signal_sqlite_error() always raises an error; an unreachable fallback.
  throw std::runtime_error(message);  // # nocov
}

// Drops R's share of the result, as result_release() does,
// but not as dbClearResult(): an Arrow stream that holds the result reads on.
// Registered by result_create() for the external pointer with the result's tag,
// see result_tag(), which result_release() checks.
// Also drops the shares of results that streams dropped on another thread,
// whose statements may hold locks.
static void result_finalize(SEXP p) {
  release_deferred_arrow_streams();
  DbResultPtr* ptr = static_cast<DbResultPtr*>(R_ExternalPtrAddr(p));
  if (ptr == NULL) {
    return;
  }
  R_ClearExternalPtr(p);
  if (*ptr) {
    (*ptr)->drop_r_share(false);
  }
  delete ptr;
}

// `is_statement` is TRUE for dbSendStatement(), see SqliteResultImpl::step().
// The external pointer owns a shared pointer to the result,
// as that of a connection owns one to the connection.
// It is R's share of the result, dropped by dbClearResult() or the finalizer;
// an Arrow stream may hold another, see SqliteArrowStream.cpp.
[[cpp11::register]]
cpp11::external_pointer<DbResultPtr> result_create(
  DbConnectionPtr* con,
  std::string sql,
  bool is_statement
) {
  // A query may need the locks of statements that streams dropped
  // on another thread, see release_deferred_arrow_streams()
  release_deferred_arrow_streams();
  return with_sqlite_errors([&]() -> SEXP {
    (*con)->check_connection();
    // Owned here until the finalizer is registered:
    // if R fails to allocate the external pointer or the finalizer,
    // the result, its statement and its share of the connection are freed.
    std::unique_ptr<DbResultPtr> res(new DbResultPtr(
      SqliteResult::create_and_send_query(*con, sql, is_statement)
    ));
    cpp11::external_pointer<DbResultPtr> res_(res.get(), false);
    cpp11::safe[R_RegisterCFinalizerEx](res_, result_finalize, TRUE);
    res.release();
    R_SetExternalPtrTag(res_, result_tag());
    // The SEXP itself, as cpp11's move constructor of an external_pointer
    // would make a new one without the tag and the finalizer.
    return static_cast<SEXP>(res_);
  });
}

[[cpp11::register]]
void result_release(cpp11::external_pointer<DbResultPtr> res) {
  // Streams that dropped their shares of results on another thread
  // drop them here first, as of this one, as on R's main thread
  release_deferred_arrow_streams();
  DbResultPtr* ptr = res.get();
  // Already cleared, also without the tag, as with new("SQLiteResult")
  // or a result saved by an RSQLite that didn't tag its results
  if (ptr == NULL) {
    return;
  }
  check_result_tag(res);
  if (*ptr && (*ptr)->busy_state() == DbResult::BS_GUARDED) {
    // Freeing it would pull the statement from under the running fetch.
    // A C++ exception, not cpp11::stop(), so that the cpp11 entry point
    // unwinds the C++ frames also with cpp11 < 0.4.6.
    throw std::runtime_error(
      "Can't clear a result, or send a query on its connection, "
      "while one of its fetches or binds is running, "
      "as from a warning or busy handler."
    );
  }
  // Finalizes the statement also while an Arrow stream holds the result:
  // the stream fails from now on.
  // Not while another thread reads one, see DbResult::Hold.
  if (*ptr) {
    DbResult::Hold hold(**ptr);
    (*ptr)->drop_r_share(true);
  }
  res.reset();
}

// Drops R's share of the result as its finalizer does, without clearing it,
// so that an Arrow stream that holds the result reads on,
// and the last share frees the statement once the stream has ended,
// failed or been released, see dbGetQueryArrow() in R.
// The result no longer counts as in use for dbDisconnect(),
// and `res` is invalid afterwards, as after dbClearResult().
[[cpp11::register]]
void result_drop_r_share(cpp11::external_pointer<DbResultPtr> res) {
  release_deferred_arrow_streams();
  DbResultPtr* ptr = res.get();
  if (ptr == NULL || !*ptr) {
    cpp11::stop("Invalid result set");
  }
  check_result_tag(res);
  // As in result_release(): the running fetch or bind needs R's share
  if ((*ptr)->busy_state() == DbResult::BS_GUARDED) {
    throw std::runtime_error(
      "Can't hand a result over to its Arrow stream "
      "while one of its fetches or binds is running, "
      "as from a warning or busy handler."
    );
  }
  {
    DbResult::Hold hold(**ptr);
    (*ptr)->drop_r_share(false);
  }
  res.reset();
}

// Claims the result for Arrow fetches, as dbSendQueryArrow() does,
// so that a data-frame fetch of it fails,
// see SqliteResultImpl::claim_fetch_kind().
// Its Arrow fetches type a column of integers as dbFetch() does
// for `bigint`, the `bigint` of the connection, see ARROW_INTEGERS
[[cpp11::register]]
void result_claim_arrow(DbResult* res, std::string bigint) {
  const ARROW_INTEGERS integers = bigint == "integer64"   ? AI_INTEGER64
                                  : bigint == "integer"   ? AI_INTEGER
                                  : bigint == "numeric"   ? AI_NUMERIC
                                  : bigint == "character" ? AI_CHARACTER
                                                          : AI_INT64;
  if (integers == AI_INT64) {
    cpp11::stop("Unknown `bigint`: %s.", bigint.c_str());
  }
  DbResult::Hold hold(*res);
  res->claim_arrow_kind(integers);
}

[[cpp11::register]]
bool result_valid(cpp11::external_pointer<DbResultPtr> res_) {
  DbResultPtr* res = res_.get();
  // Expired, also without the tag, as in result_release()
  if (res == NULL) {
    return false;
  }
  check_result_tag(res_);
  return *res && (*res)->is_active();
}

// Each message as many times as it arose
static void raise_fetch_warnings(const FetchWarnings& warnings) {
  for (size_t i = 0; i < warnings.size(); ++i) {
    for (int64_t k = 0; k < warnings[i].count; ++k) {
      cpp11::warning("%s", warnings[i].message.c_str());
    }
  }
}

// The SQLite error of a fetch, with the rows that the fetch read before it,
// is returned as a list of class "RSQLite_fetch_error"
// rather than raised through with_sqlite_errors(),
// and check_fetch_error() in R raises it, see R/conditions.R.
// An error raised from here through cpp11 stays referenced
// by cpp11's unwind token until the next error that unwinds through it,
// and with it the rows.
//
// The warnings about the values come once the fetch has returned,
// as plain warnings without a call:
// their handlers find the result as the fetch left it, not busy.
// A warning made an error, as with options(warn = 2), or a handler that exits
// drops the rows of this fetch, which count as fetched,
// and the next fetch goes on after them.
// Before an SQLite error, the warnings about the values of the rows
// read before it come first.
[[cpp11::register]]
cpp11::list result_fetch(DbResult* res, const int n) {
  std::string message;
  int extended_code = SQLITE_ERROR;
  std::unique_ptr<cpp11::sexp> rows;
  FetchWarnings warnings;
  try {
    cpp11::list out = res->fetch(n, warnings);
    raise_fetch_warnings(warnings);
    return out;
  } catch (SqliteError& e) {
    message = e.what();
    extended_code = e.extended_code();
    rows = e.take_rows();
  }
  raise_fetch_warnings(warnings);

  using namespace cpp11::literals;
  cpp11::writable::list out(
    {
      "message"_nm = message,
      "extended_code"_nm = extended_code,
      "rows"_nm = static_cast<SEXP>(*rows),
    }
  );
  out.attr("class") = "RSQLite_fetch_error";
  return out;
}

namespace {

// The external pointers of the nanoarrow package, see its nanoarrow/r.h,
// made here so that RSQLite doesn't need nanoarrow to build:
// a struct allocated with malloc(),
// with a NULL release callback until it is filled,
// the class "nanoarrow_array", "nanoarrow_schema" or "nanoarrow_array_stream",
// and a finalizer that releases a filled struct and frees it.
template <typename T>
void arrow_xptr_finalize(SEXP xptr) {
  T* p = static_cast<T*>(R_ExternalPtrAddr(xptr));
  if (p == NULL) {
    return;
  }
  if (p->release != NULL) {
    p->release(p);
  }
  free(p);
  R_ClearExternalPtr(xptr);
}

template <typename T>
cpp11::sexp arrow_owning_xptr(const char* cls) {
  // Owned here until the finalizer is registered, as in result_create()
  std::unique_ptr<T, void (*)(void*)> p(
    static_cast<T*>(malloc(sizeof(T))),
    free
  );
  if (!p) {
    throw std::bad_alloc();
  }
  p->release = NULL;
  cpp11::sexp xptr(
    cpp11::safe[R_MakeExternalPtr](p.get(), R_NilValue, R_NilValue)
  );
  cpp11::safe[R_RegisterCFinalizerEx](xptr, arrow_xptr_finalize<T>, TRUE);
  p.release();
  xptr.attr("class") = cls;
  return xptr;
}

// The stream of a nanoarrow_array_stream that hasn't been released,
// as nanoarrow::as_nanoarrow_array_stream() returns it
struct ArrowArrayStream* arrow_stream_from_xptr(SEXP xptr) {
  struct ArrowArrayStream* stream = NULL;
  if (TYPEOF(xptr) == EXTPTRSXP &&
      Rf_inherits(xptr, "nanoarrow_array_stream")) {
    stream = static_cast<struct ArrowArrayStream*>(R_ExternalPtrAddr(xptr));
  }
  if (stream == NULL || stream->release == NULL) {
    cpp11::stop("`stream` must be a nanoarrow_array_stream.");
  }
  return stream;
}

// The unit of a time, timestamp or duration in `view`
ARROW_UNIT requested_arrow_unit(const struct ArrowSchemaView& view) {
  switch (view.time_unit) {
  case NANOARROW_TIME_UNIT_SECOND:
    return AU_SECOND;
  case NANOARROW_TIME_UNIT_MILLI:
    return AU_MILLI;
  case NANOARROW_TIME_UNIT_MICRO:
    return AU_MICRO;
  case NANOARROW_TIME_UNIT_NANO:
  default:
    return AU_NANO;
  }
}

// The Arrow type of `schema`, a child of a requested schema,
// of the kind AK_UNDECIDED for a type that a column can't build:
// the types that a first chunk decides, int8 to int64, uint8 to uint64,
// bool, float, large_utf8, large_binary, date64,
// and time, timestamp and duration in any unit, see SqliteArrowColumn.h.
// nanoarrow has checked that time32 is in seconds or milliseconds
// and time64 in microseconds or nanoseconds.
// A timestamp keeps its time zone as it is, without checking it,
// also one that names no zone, such as "Not/AZone":
// it is only metadata, and a check would need a time zone database
// that the worker threads of a stream can't take from R;
// an empty one is none, as in Arrow's format.
ArrowColumnType requested_arrow_type(const struct ArrowSchema* schema) {
  struct ArrowSchemaView view;
  struct ArrowError error;
  ArrowErrorInit(&error);
  check_arrow(
    ArrowSchemaViewInit(&view, schema, &error),
    "Can't read the requested Arrow schema",
    &error
  );
  if (view.extension_name.size_bytes > 0) {
    return ArrowColumnType();
  }
  switch (view.type) {
  case NANOARROW_TYPE_NA:
    return AK_NA;
  case NANOARROW_TYPE_BOOL:
    return AK_BOOL;
  case NANOARROW_TYPE_INT8:
    return AK_INT8;
  case NANOARROW_TYPE_INT16:
    return AK_INT16;
  case NANOARROW_TYPE_INT32:
    return AK_INT32;
  case NANOARROW_TYPE_INT64:
    return AK_INT64;
  case NANOARROW_TYPE_UINT8:
    return AK_UINT8;
  case NANOARROW_TYPE_UINT16:
    return AK_UINT16;
  case NANOARROW_TYPE_UINT32:
    return AK_UINT32;
  case NANOARROW_TYPE_UINT64:
    return AK_UINT64;
  case NANOARROW_TYPE_FLOAT:
    return AK_FLOAT;
  case NANOARROW_TYPE_DOUBLE:
    return AK_DOUBLE;
  case NANOARROW_TYPE_STRING:
    return AK_STRING;
  case NANOARROW_TYPE_BINARY:
    return AK_BINARY;
  case NANOARROW_TYPE_LARGE_STRING:
    return AK_LARGE_STRING;
  case NANOARROW_TYPE_LARGE_BINARY:
    return AK_LARGE_BINARY;
  case NANOARROW_TYPE_DATE32:
    return AK_DATE32;
  case NANOARROW_TYPE_DATE64:
    return AK_DATE64;
  case NANOARROW_TYPE_TIME32:
    return ArrowColumnType(AK_TIME32, requested_arrow_unit(view));
  case NANOARROW_TYPE_TIME64:
    return ArrowColumnType(AK_TIME64, requested_arrow_unit(view));
  case NANOARROW_TYPE_DURATION:
    return ArrowColumnType(AK_DURATION, requested_arrow_unit(view));
  case NANOARROW_TYPE_TIMESTAMP:
    return ArrowColumnType(
      AK_TIMESTAMP,
      requested_arrow_unit(view),
      view.timezone == NULL ? "" : view.timezone
    );
  default:
    return ArrowColumnType();
  }
}

// The nanoarrow_schema of the external pointer `schema_xptr`,
// NULL if it isn't one or has been released
const struct ArrowSchema* requested_schema_from_xptr(SEXP schema_xptr) {
  struct ArrowSchema* schema = NULL;
  if (TYPEOF(schema_xptr) == EXTPTRSXP &&
      Rf_inherits(schema_xptr, "nanoarrow_schema")) {
    schema = static_cast<struct ArrowSchema*>(R_ExternalPtrAddr(schema_xptr));
  }
  if (schema == NULL || schema->release == NULL) {
    return NULL;
  }
  return schema;
}

// The Arrow type of `child`, requested for the column `j`, 0-based;
// fails for a type that a column can't build, see requested_arrow_type()
ArrowColumnType requested_column_type(
  const struct ArrowSchema* child,
  const int64_t j
) {
  const ArrowColumnType type = requested_arrow_type(child);
  if (type.kind == AK_UNDECIDED) {
    char name[128];
    ArrowSchemaToString(child, name, sizeof(name), 0);
    throw ArrowRequestError(
      std::string("Can't build Arrow arrays of type ") + name +
      ", requested for column " + std::to_string(j + 1) + "."
    );
  }
  return type;
}

// The Arrow type of the format string `format`, requested for the column `j`,
// as request_arrow_schema() in R keeps a type that it has checked
ArrowColumnType requested_format_type(const char* format, const int64_t j) {
  nanoarrow::UniqueSchema schema;
  ArrowSchemaInit(schema.get());
  check_arrow(
    ArrowSchemaSetFormat(schema.get(), format),
    "Can't set the requested Arrow format"
  );
  return requested_column_type(schema.get(), j);
}

// The Arrow types that `requested` requests for the columns of a result,
// see SqliteArrowColumn.h, either
// - a nanoarrow_schema of a struct type, whose children request the types
//   by position, as for the internal fetches, or
// - a list of class RSQLite_requested_types with one element for each column:
//   the nanoarrow_schema of its type, or the Arrow format string of a type
//   checked before, or NULL for a column whose type the first chunk decides,
//   of the kind AK_UNDECIDED in `kinds`, see request_arrow_schema() in R.
// Only their types count: the columns keep their names, are always nullable,
// and carry no metadata or flags of `schema` or its children.
// False for NULL, which requests none.
// Fails for a type that a column can't build, before any row is read;
// SqliteResultImpl::check_arrow_request() checks the number of columns.
bool requested_arrow_kinds(
  SEXP requested,
  std::vector<ArrowColumnType>& kinds
) {
  if (requested == R_NilValue) {
    return false;
  }
  kinds.clear();

  if (TYPEOF(requested) == VECSXP &&
      Rf_inherits(requested, "RSQLite_requested_types")) {
    const R_xlen_t n = Rf_xlength(requested);
    kinds.reserve(static_cast<size_t>(n));
    for (R_xlen_t j = 0; j < n; ++j) {
      SEXP child_xptr = VECTOR_ELT(requested, j);
      if (child_xptr == R_NilValue) {
        kinds.push_back(ArrowColumnType());
        continue;
      }
      if (TYPEOF(child_xptr) == STRSXP && Rf_xlength(child_xptr) == 1 &&
          STRING_ELT(child_xptr, 0) != NA_STRING) {
        kinds.push_back(
          requested_format_type(CHAR(STRING_ELT(child_xptr, 0)), j)
        );
        continue;
      }
      const struct ArrowSchema* child = requested_schema_from_xptr(child_xptr);
      if (child == NULL) {
        cpp11::stop(
          "The requested types must be NULL, Arrow formats "
          "or nanoarrow_schema objects."
        );
      }
      kinds.push_back(requested_column_type(child, j));
    }
    return true;
  }

  const struct ArrowSchema* schema = requested_schema_from_xptr(requested);
  if (schema == NULL || std::strcmp(schema->format, "+s") != 0) {
    cpp11::stop("`schema` must be NULL or a struct nanoarrow_schema.");
  }
  kinds.reserve(static_cast<size_t>(schema->n_children));
  for (int64_t i = 0; i < schema->n_children; ++i) {
    kinds.push_back(requested_column_type(schema->children[i], i));
  }
  return true;
}

}  // namespace

// The storage classes of a bit set of ArrowCoercion, as SQLite names them,
// such as "text or blob" or "integer, real or blob"
static std::string format_storage_classes(const unsigned classes) {
  static const char* const names[] = { "integer", "real", "text", "blob" };
  std::vector<const char*> present;
  for (int type = SQLITE_INTEGER; type <= SQLITE_BLOB; ++type) {
    if (classes & (1u << type)) {
      present.push_back(names[type - SQLITE_INTEGER]);
    }
  }
  std::string out;
  for (size_t i = 0; i < present.size(); ++i) {
    if (i > 0) {
      out += (i + 1 == present.size()) ? " or " : ", ";
    }
    out += present[i];
  }
  return out;
}

// The values of a chunk that the column types changed, for warn_coercions(),
// as a list of the vectors `column`, `type`, `kind`, `classes` and `count`
// with one element for each column and kind; NULL if there are none.
// Also used by the Arrow stream, see SqliteArrowStream.cpp.
cpp11::sexp coercions_as_list(const std::vector<ArrowCoercion>& coercions) {
  if (coercions.empty()) {
    return R_NilValue;
  }
  static const char* const kinds[CK_COUNT] = { "converted",    "rounded",
                                               "truncated",    "out_of_range",
                                               "invalid_utf8", "unparsable",
                                               "null_type" };
  const R_xlen_t n = static_cast<R_xlen_t>(coercions.size());
  cpp11::writable::strings column(n), type(n), kind(n), classes(n);
  cpp11::writable::doubles count(n);
  for (R_xlen_t i = 0; i < n; ++i) {
    const ArrowCoercion& entry = coercions[static_cast<size_t>(i)];
    column[i] = entry.column;
    type[i] = entry.type;
    kind[i] = kinds[entry.kind];
    classes[i] = format_storage_classes(entry.classes);
    // Exact up to 2^53
    count[i] = static_cast<double>(entry.count);
  }

  using namespace cpp11::literals;
  return cpp11::writable::list(
    { "column"_nm = column,
      "type"_nm = type,
      "kind"_nm = kind,
      "classes"_nm = classes,
      "count"_nm = count }
  );
}

// The values that the column types changed in the Arrow chunks that a stream
// read on another thread, see SqliteArrowStream.cpp, as coercions_as_list()
// returns them, or NULL; the result forgets them.
// flush_thread_warnings() in R raises them as warnings
// before R's calls on the result:
// raising them here, or in the conversion of an argument,
// would let a handler clear the result under the call.
// Fails at once while another thread reads a stream of the result,
// see DbResult::Hold.
// Also drops the shares of results that streams dropped on another thread.
[[cpp11::register]]
SEXP result_take_thread_coercions(SEXP res) {
  release_deferred_arrow_streams();
  check_result_tag(res);
  DbResultPtr* ptr = static_cast<DbResultPtr*>(R_ExternalPtrAddr(res));
  if (ptr == NULL || !*ptr) {
    return R_NilValue;
  }
  std::vector<ArrowCoercion> coercions;
  (*ptr)->take_thread_coercions(coercions);
  return coercions_as_list(coercions);
}

// At most `n` rows, all of them for -1, as a nanoarrow_array of a struct type,
// see SqliteArrowChunkSink.h, in the element `chunk` of a list,
// with the column types that `requested_schema` requests unless it is NULL,
// see requested_arrow_kinds(),
// the values that the column types changed in its element `coercions`,
// see coercions_as_list(),
// and the execution of the result in its element `execution`.
// fetch_arrow_chunk_warn() in R warns about them, once the fetch has returned:
// a handler of the warnings finds the result as the fetch left it, not busy.
// If the warnings don't return, it hands the chunk back to the result
// with result_keep_arrow_chunk(), see SqliteResultImpl::fetch_arrow_chunk().
// Called by dbFetchArrowChunk() through fetch_arrow_chunk_warn().
// Its SQLite error has no `rows` field, see SqliteArrowChunkSink.h.
[[cpp11::register]]
SEXP result_fetch_arrow_chunk(SEXP res, const int n, SEXP requested_schema) {
  if (n == 0 || n < -1) {
    cpp11::stop("`n` must be positive, or -1 for all rows.");
  }
  std::vector<ArrowColumnType> kinds;
  const bool requested = requested_arrow_kinds(requested_schema, kinds);
  // A share of the result, which keeps it alive while R allocates below:
  // a finalizer that R runs then may clear it
  check_result_tag(res);
  DbResultPtr* ptr = static_cast<DbResultPtr*>(R_ExternalPtrAddr(res));
  if (ptr == NULL || !*ptr) {
    cpp11::stop("Invalid result set");
  }
  // Declared first, so that it protects the value it returns
  // while the share of the result is dropped, which may free the result
  cpp11::sexp out_sexp;
  const DbResultPtr result = *ptr;
  // Taken from the result before R allocates, as a finalizer may also fetch,
  // and owned here until it moves to the external pointers.
  // The result is held until the chunk is taken, see DbResult::Hold,
  // not while R allocates.
  int64_t execution;
  nanoarrow::UniqueArray array;
  nanoarrow::UniqueSchema schema;
  std::vector<ArrowCoercion> coercions;
  {
    DbResult::Hold hold(*result);
    with_sqlite_errors([&] {
      result->fetch_arrow_chunk(n, requested ? &kinds : NULL);
    });
    execution = result->executions();
    result->take_arrow_chunk(array.get(), schema.get(), coercions);
  }
  try {
    cpp11::sexp array_xptr(
      arrow_owning_xptr<struct ArrowArray>("nanoarrow_array")
    );
    cpp11::sexp schema_xptr(
      arrow_owning_xptr<struct ArrowSchema>("nanoarrow_schema")
    );
    using namespace cpp11::literals;
    cpp11::writable::list out(
      { "chunk"_nm = R_NilValue,
        "coercions"_nm = coercions_as_list(coercions),
        // Exact up to 2^53
        "execution"_nm = static_cast<double>(execution) }
    );
    out_sexp = out;

    array.move(static_cast<struct ArrowArray*>(R_ExternalPtrAddr(array_xptr)));
    schema.move(
      static_cast<struct ArrowSchema*>(R_ExternalPtrAddr(schema_xptr))
    );
    // The schema of a nanoarrow_array lives in the tag of its external
    // pointer, which keeps it alive as long as the array
    R_SetExternalPtrTag(array_xptr, schema_xptr);
    SET_VECTOR_ELT(out_sexp, 0, array_xptr);
    return out_sexp;
  } catch (...) {
    // A failed allocation hands the chunk back to the result,
    // with the values to report, for the next fetch.
    // Through no R API: the R error may still be unwinding.
    // If that fails too, or another thread holds the result,
    // the chunk is released here.
    try {
      DbResult::Hold hold(*result);
      result->keep_arrow_chunk(array.get(), schema.get(), coercions, execution);
    } catch (...) {}
    throw;
  }
}

// Hands a chunk of result_fetch_arrow_chunk() back to the result `res`,
// for the next fetch, unless it was cleared or bound again since;
// `chunk` is released then.
// `execution` is the element of the same name that came with the chunk.
[[cpp11::register]]
void result_keep_arrow_chunk(SEXP res, SEXP chunk, const double execution) {
  check_result_tag(res);
  DbResultPtr* ptr = static_cast<DbResultPtr*>(R_ExternalPtrAddr(res));
  if (ptr == NULL || !*ptr) {
    return;
  }

  struct ArrowArray* array = static_cast<struct ArrowArray*>(
    TYPEOF(chunk) == EXTPTRSXP ? R_ExternalPtrAddr(chunk) : NULL
  );
  SEXP schema_xptr =
    TYPEOF(chunk) == EXTPTRSXP ? R_ExternalPtrTag(chunk) : R_NilValue;
  struct ArrowSchema* schema = static_cast<struct ArrowSchema*>(
    TYPEOF(schema_xptr) == EXTPTRSXP ? R_ExternalPtrAddr(schema_xptr) : NULL
  );
  if (array == NULL || array->release == NULL || schema == NULL ||
      schema->release == NULL) {
    cpp11::stop("`chunk` must be a chunk of `result_fetch_arrow_chunk()`.");
  }
  // Not while another thread holds the result, see DbResult::Hold:
  // `chunk` is released then, as when the result has been bound again
  std::unique_ptr<DbResult::Hold> hold;
  try {
    hold.reset(new DbResult::Hold(**ptr));
  } catch (const ResultInUse&) {
    return;
  }
  // A chunk reports its values once, see fetch_arrow_chunk_warn()
  std::vector<ArrowCoercion> coercions;
  (*ptr)->keep_arrow_chunk(
    array,
    schema,
    coercions,
    static_cast<int64_t>(execution)
  );
}

// The rows of the current execution of `res` as a nanoarrow_array_stream,
// fetched lazily in chunks of at most `n` rows, all of them for -1,
// see SqliteArrowStream.cpp,
// with the column types that `schema_xptr` requests unless it is NULL,
// see requested_arrow_kinds().
// Called by dbFetchArrow() through read_arrow_stream().
[[cpp11::register]]
SEXP result_create_arrow_stream(SEXP res, const int n, SEXP schema_xptr) {
  check_result_tag(res);
  DbResultPtr* ptr = static_cast<DbResultPtr*>(R_ExternalPtrAddr(res));
  if (ptr == NULL || !*ptr) {
    cpp11::stop("Invalid result set");
  }
  if (n == 0 || n < -1) {
    cpp11::stop("`n` must be positive, or -1 for all rows.");
  }
  std::vector<ArrowColumnType> kinds;
  const bool requested = requested_arrow_kinds(schema_xptr, kinds);
  cpp11::sexp stream_xptr(
    arrow_owning_xptr<struct ArrowArrayStream>("nanoarrow_array_stream")
  );
  init_arrow_stream(
    static_cast<struct ArrowArrayStream*>(R_ExternalPtrAddr(stream_xptr)),
    *ptr,
    n,
    requested ? &kinds : NULL
  );
  return stream_xptr;
}

// The message why the fetches of `res` can't take the column types that
// `requested` requests, see requested_arrow_kinds(), or NULL if they can:
// one buildable type for each column, those that the first chunk
// of the execution has fixed, and while a stream of the execution exists
// but no chunk has fixed them, those of `in_force`, the request that
// the stream reads with, see SqliteResultImpl::check_arrow_request().
// Reads no row and leaves the result as it was, also unclaimed.
// Other errors, such as of a result that another thread uses, are raised.
// Called by the DBI Arrow methods before they keep a requested schema,
// see request_arrow_schema() in R.
[[cpp11::register]]
SEXP result_check_arrow_request(DbResult* res, SEXP requested, SEXP in_force) {
  std::string message;
  try {
    std::vector<ArrowColumnType> kinds, in_force_kinds;
    const bool has_request = requested_arrow_kinds(requested, kinds);
    const bool has_in_force = requested_arrow_kinds(in_force, in_force_kinds);
    DbResult::Hold hold(*res);
    res->check_arrow_request(
      has_request ? &kinds : NULL,
      has_in_force ? &in_force_kinds : NULL
    );
    return R_NilValue;
  } catch (const ArrowRequestError& e) {
    message = e.what();
  }
  return cpp11::as_sexp(message);
}

[[cpp11::register]]
void result_bind(DbResult* res, cpp11::list params) {
  with_sqlite_errors([&] { res->bind(params); });
}

// Binds the rows of `stream`, a nanoarrow_array_stream of struct arrays,
// taking the child `indexes[k]`, 0-based, for placeholder k + 1.
// The result takes the stream over, unless it refuses the stream's types.
// Called by dbBindArrow() through bind_arrow_stream() in R.
[[cpp11::register]]
void result_bind_arrow_stream(
  DbResult* res,
  SEXP stream,
  cpp11::integers indexes
) {
  struct ArrowArrayStream* array_stream = arrow_stream_from_xptr(stream);
  const std::vector<int> param_indexes(indexes.begin(), indexes.end());
  with_sqlite_errors([&] { res->bind_arrow(array_stream, param_indexes); });
}

static const struct ArrowSchema* arrow_schema_from_xptr(SEXP schema_xptr) {
  struct ArrowSchema* schema = NULL;
  if (TYPEOF(schema_xptr) == EXTPTRSXP &&
      Rf_inherits(schema_xptr, "nanoarrow_schema")) {
    schema = static_cast<struct ArrowSchema*>(R_ExternalPtrAddr(schema_xptr));
  }
  if (schema == NULL || schema->release == NULL) {
    cpp11::stop("`schema` must be a nanoarrow_schema.");
  }
  return schema;
}

// Checks a stream by its schema `schema_xptr`
// against the placeholders as result_bind_arrow_stream() will,
// before bind_arrow_stream() in R reads any of its arrays,
// and returns whether it must read the stream to its end first,
// see DbResult::must_read_arrow_params_first()
[[cpp11::register]]
bool result_check_arrow_params(
  DbResult* res,
  SEXP schema_xptr,
  cpp11::integers indexes
) {
  const struct ArrowSchema* schema = arrow_schema_from_xptr(schema_xptr);
  const std::vector<int> param_indexes(indexes.begin(), indexes.end());
  return with_sqlite_errors([&] {
    return res->check_arrow_params(schema, param_indexes);
  });
}

// Whether result_bind_arrow_stream() can bind each child
// of the struct schema `schema_xptr`, for dbAppendTableArrow() in R
[[cpp11::register]]
cpp11::logicals arrow_schema_can_bind(SEXP schema_xptr) {
  const struct ArrowSchema* schema = arrow_schema_from_xptr(schema_xptr);
  const R_xlen_t n = static_cast<R_xlen_t>(schema->n_children);
  std::vector<bool> can_bind(n);
  with_sqlite_errors([&] {
    for (R_xlen_t k = 0; k < n; ++k) {
      can_bind[k] =
        SqliteArrowParamSource::can_bind_column(schema->children[k]);
    }
  });
  cpp11::writable::logicals out(n);
  for (R_xlen_t k = 0; k < n; ++k) {
    out[k] = can_bind[k] ? TRUE : FALSE;
  }
  return out;
}

// The first value beyond INT64_MAX in the uint64 child `column`, 0-based,
// of the struct array `array_xptr` of the type `schema_xptr`,
// as a list of its row, 1-based, and the value as a string, or NULL.
// The fallback of dbAppendTableArrow() in R converts uint64 to integer64,
// where such a value would wrap or become NA, and refuses it instead,
// as SqliteArrowParamSource::bind_parameter() refuses it.
// Unlike there, a null row of the struct array is checked too:
// the fallback binds the values of the children for it.
[[cpp11::register]]
SEXP arrow_uint64_beyond_int64(SEXP array_xptr, SEXP schema_xptr, int column) {
  const struct ArrowSchema* schema = arrow_schema_from_xptr(schema_xptr);
  struct ArrowArray* array = NULL;
  if (TYPEOF(array_xptr) == EXTPTRSXP &&
      Rf_inherits(array_xptr, "nanoarrow_array")) {
    array = static_cast<struct ArrowArray*>(R_ExternalPtrAddr(array_xptr));
  }
  if (array == NULL || array->release == NULL) {
    cpp11::stop("`array` must be a nanoarrow_array.");
  }
  int64_t found_row = -1;
  uint64_t found_value = 0;
  with_sqlite_errors([&] {
    struct ArrowError error;
    ArrowErrorInit(&error);
    nanoarrow::UniqueArrayView view;
    check_arrow(
      ArrowArrayViewInitFromSchema(view.get(), schema, &error),
      "Can't read the schema of the Arrow parameters",
      &error
    );
    check_arrow(
      ArrowArrayViewSetArray(view.get(), array, &error),
      "Can't read the Arrow parameters",
      &error
    );
    if (column < 0 || column >= view->n_children ||
        view->children[column]->storage_type != NANOARROW_TYPE_UINT64) {
      throw std::runtime_error("Internal error: not a uint64 column.");
    }
    const struct ArrowArrayView* values = view->children[column];
    for (int64_t row = 0; row < view->length; ++row) {
      // The offset of the struct array applies to its children,
      // whose views add only their own offsets
      const int64_t i = view->offset + row;
      if (ArrowArrayViewIsNull(values, i)) {
        continue;
      }
      const uint64_t value = ArrowArrayViewGetUIntUnsafe(values, i);
      if (value > static_cast<uint64_t>(INT64_MAX)) {
        found_row = row;
        found_value = value;
        return;
      }
    }
  });
  if (found_row < 0) {
    return R_NilValue;
  }
  return cpp11::writable::list(
    { cpp11::as_sexp(static_cast<double>(found_row + 1)),
      cpp11::as_sexp(std::to_string(found_value)) }
  );
}

// Held for the whole call, as every call that uses the statement is,
// so that they fail at once while another thread reads an Arrow stream
// of the result, see DbResult::Hold, as the other calls do

[[cpp11::register]]
bool result_has_completed(DbResult* res) {
  DbResult::Hold hold(*res);
  return res->complete();
}

[[cpp11::register]]
SEXP result_rows_fetched(DbResult* res) {
  int64_t n;
  {
    DbResult::Hold hold(*res);
    n = res->n_rows_fetched();
  }
  return row_count_as_sexp(n);
}

[[cpp11::register]]
SEXP result_rows_affected(DbResult* res) {
  int64_t n;
  {
    DbResult::Hold hold(*res);
    n = res->n_rows_affected();
  }
  return row_count_as_sexp(n);
}

[[cpp11::register]]
cpp11::list result_column_info(DbResult* res) {
  return res->get_column_info();
}

// The names of the columns of `res`, without reading a row,
// for the `schema` argument of the DBI Arrow methods, see
// resolve_arrow_schema()
[[cpp11::register]]
cpp11::strings result_column_names(SqliteResult* res) {
  // R allocates, see DbResult::Hold
  DbResult::Hold hold(*res, true);
  return res->get_column_names();
}

[[cpp11::register]]
cpp11::strings result_get_placeholder_names(SqliteResult* res) {
  // R allocates, see DbResult::Hold
  DbResult::Hold hold(*res, true);
  return res->get_placeholder_names();
}

// For the tests: a count of rows from R.
// The cast to int64_t is undefined for a value that it can't hold,
// so the range is checked first; the check also fails for NA and NaN.
static int64_t row_count_from_double(double n) {
  if (!(n >= 0 && n <= 9007199254740992.0) ||
      static_cast<double>(static_cast<int64_t>(n)) != n) {
    cpp11::stop("`n` must be a whole number from 0 to 2^53.");
  }
  return static_cast<int64_t>(n);
}

// For the tests: sets the number of rows fetched from the statement
[[cpp11::register]]
void result_set_rows_fetched(SqliteResult* res, double n) {
  const int64_t rows = row_count_from_double(n);
  DbResult::Hold hold(*res);
  res->set_rows_fetched(rows);
}

// For the tests: sets the number of rows the statement has changed so far
[[cpp11::register]]
void result_set_rows_affected(SqliteResult* res, double n) {
  const int64_t rows = row_count_from_double(n);
  DbResult::Hold hold(*res);
  res->set_rows_affected(rows);
}

// For the tests: lowers the bytes of text or blobs that a utf8 or binary
// column of an Arrow chunk of `res` holds, from the 2^31 - 1 that their
// 32-bit offsets address, so that the tests of the limit need little memory.
// The cast to int64_t is undefined for a value that it can't hold,
// so the range is checked first; the check also fails for NA and NaN.
[[cpp11::register]]
void result_set_arrow_max_bytes(SqliteResult* res, double max_bytes) {
  if (!(max_bytes >= 0 && max_bytes <= INT32_MAX) ||
      static_cast<double>(static_cast<int64_t>(max_bytes)) != max_bytes) {
    cpp11::stop("`max_bytes` must be a whole number from 0 to 2^31 - 1.");
  }
  DbResult::Hold hold(*res);
  res->set_arrow_max_bytes(static_cast<int64_t>(max_bytes));
}

// For the tests: pauses a read on another thread after the `n`-th row
// of its next Arrow fetch of `res`, see pause_for_tests(),
// until result_arrow_stream_thread_resume()
[[cpp11::register]]
void result_set_pause_after_rows(SqliteResult* res, int n) {
  if (n < 1) {
    cpp11::stop("`n` must be positive.");
  }
  DbResult::Hold hold(*res);
  res->set_pause_after_rows(n);
}

// For the tests: simulates an interrupt after the `n`-th row of the next
// Arrow fetch of `res` that reads that many, until the next bind,
// see SqliteResultImpl::check_interrupt()
[[cpp11::register]]
void result_set_interrupt_after_rows(SqliteResult* res, int n) {
  if (n < 1) {
    cpp11::stop("`n` must be positive.");
  }
  DbResult::Hold hold(*res);
  res->set_interrupt_after_rows(n);
}

namespace {

// For the tests: counts the rows of a fetch,
// and declines the row after the first `n`
class DecliningRowSink : public SqliteRowSink {
  const int64_t n_;
  int64_t count_;

public:
  explicit DecliningRowSink(int64_t n) : n_(n), count_(0) {}

  bool takes_row() {
    return count_ < n_;
  }
  void append() {
    ++count_;
  }
  int64_t remaining() const {
    return -1;
  }
  cpp11::sexp finish(bool) {
    return R_NilValue;
  }

  int64_t count() const {
    return count_;
  }
};

}  // namespace

// For the tests: fetches `n` rows without converting them,
// through a sink that declines the next row, see SqliteRowSink::takes_row().
// Returns the number of rows fetched.
[[cpp11::register]]
SEXP result_fetch_declining(DbResult* res, double n) {
  return with_sqlite_errors([&] {
    DecliningRowSink sink(row_count_from_double(n));
    res->fetch_into(sink);
    return row_count_as_sexp(sink.count());
  });
}

// For the tests: a thread that calls an Arrow stream, as arrow's scanner
// or Acero do, see result_arrow_stream_thread_start().
// Only C and C++ run on it, whose exceptions would end the process.
namespace {

struct StreamThread {
  std::thread thread;
  std::mutex mutex;
  std::condition_variable changed;
  bool paused;
  bool resume;
  bool done;
  // The error code and get_last_error() of the call that failed, if any
  int code;
  std::string message;
  nanoarrow::UniqueSchema schema;
  std::vector<nanoarrow::UniqueArray> chunks;

  StreamThread()
      : paused(false), resume(false), done(false), code(NANOARROW_OK) {}
};

std::unique_ptr<StreamThread> stream_thread;

// Calls `callback` of `stream` as result_arrow_stream_thread_start() says
void run_stream_thread(
  StreamThread* t,
  struct ArrowArrayStream* stream,
  const std::string& callback
) {
  int code = NANOARROW_OK;
  try {
    if (callback == "release") {
      stream->release(stream);
    } else if (callback == "get_schema" || callback == "read") {
      code = stream->get_schema(stream, t->schema.get());
    }
    while (code == NANOARROW_OK &&
           (callback == "get_next" || callback == "read")) {
      nanoarrow::UniqueArray array;
      code = stream->get_next(stream, array.get());
      if (code != NANOARROW_OK || array->release == NULL) {
        break;
      }
      t->chunks.push_back(std::move(array));
      if (callback == "get_next") {
        // For the conversion of the chunk in R
        code = stream->get_schema(stream, t->schema.get());
        break;
      }
    }
    if (code != NANOARROW_OK) {
      const char* message = stream->get_last_error(stream);
      t->message = message != NULL ? message : "";
    }
  } catch (...) {
    code = -1;
  }
  std::lock_guard<std::mutex> lock(t->mutex);
  t->code = code;
  t->done = true;
  t->changed.notify_all();
}

}  // namespace

// Joins a test thread that the tests left running, before the package's code
// goes away, see R_unload_RSQLite(): a std::thread that is never joined
// ends the process
void join_stream_thread_for_tests() {
  if (!stream_thread) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(stream_thread->mutex);
    stream_thread->resume = true;
    stream_thread->changed.notify_all();
  }
  stream_thread->thread.join();
  stream_thread.reset();
}

// The read on another thread waits here,
// after the row that SqliteResultImpl::set_pause_after_rows() names,
// until result_arrow_stream_thread_resume()
void pause_for_tests() {
  StreamThread* t = stream_thread.get();
  if (t == NULL) {
    return;
  }
  std::unique_lock<std::mutex> lock(t->mutex);
  t->paused = true;
  t->changed.notify_all();
  t->changed.wait(lock, [t] { return t->resume; });
  t->paused = false;
  t->resume = false;
}

// For the tests: starts a thread that calls the Arrow stream `stream`,
// "get_schema", "get_next" or "release" once,
// or "read" it: get_schema() and get_next() until its end or an error.
// See result_arrow_stream_thread_join() for the outcome.
[[cpp11::register]]
void result_arrow_stream_thread_start(SEXP stream, std::string callback) {
  struct ArrowArrayStream* p = arrow_stream_from_xptr(stream);
  if (p == NULL) {
    cpp11::stop("`stream` must be a nanoarrow_array_stream.");
  }
  if (callback != "get_schema" && callback != "get_next" &&
      callback != "release" && callback != "read") {
    cpp11::stop("`callback` must be get_schema, get_next, release or read.");
  }
  if (stream_thread) {
    cpp11::stop("A stream thread is running.");
  }
  stream_thread.reset(new StreamThread());
  StreamThread* t = stream_thread.get();
  try {
    t->thread = std::thread(run_stream_thread, t, p, callback);
  } catch (...) {
    stream_thread.reset();
    throw;
  }
}

// For the tests: waits until the thread has paused, see pause_for_tests(),
// and returns TRUE, or until it has returned, and returns FALSE
[[cpp11::register]]
bool result_arrow_stream_thread_wait() {
  StreamThread* t = stream_thread.get();
  if (t == NULL) {
    cpp11::stop("No stream thread is running.");
  }
  std::unique_lock<std::mutex> lock(t->mutex);
  if (!t->changed.wait_for(lock, std::chrono::seconds(60), [t] {
        return t->paused || t->done;
      })) {
    cpp11::stop("The stream thread neither paused nor returned.");
  }
  return t->paused;
}

// For the tests: lets a paused thread go on
[[cpp11::register]]
void result_arrow_stream_thread_resume() {
  StreamThread* t = stream_thread.get();
  if (t == NULL) {
    cpp11::stop("No stream thread is running.");
  }
  std::lock_guard<std::mutex> lock(t->mutex);
  t->resume = true;
  t->changed.notify_all();
}

// For the tests: waits for the thread, letting it go on if it has paused,
// and returns a list of the error code of its last call, `code`,
// the message of get_last_error() on the thread if that failed, or NA,
// `message`, the schema it read, `schema`, or NULL,
// and the chunks it read, `chunks`, as nanoarrow_array objects;
// NULL if no thread runs
[[cpp11::register]]
SEXP result_arrow_stream_thread_join() {
  if (!stream_thread) {
    return R_NilValue;
  }
  {
    std::lock_guard<std::mutex> lock(stream_thread->mutex);
    stream_thread->resume = true;
    stream_thread->changed.notify_all();
  }
  stream_thread->thread.join();
  std::unique_ptr<StreamThread> t(stream_thread.release());
  if (t->code == -1) {
    cpp11::stop("The stream thread failed.");
  }

  cpp11::sexp schema(R_NilValue);
  if (t->schema->release != NULL) {
    schema = arrow_owning_xptr<struct ArrowSchema>("nanoarrow_schema");
    t->schema.move(static_cast<struct ArrowSchema*>(R_ExternalPtrAddr(schema)));
  }
  cpp11::writable::list chunks(static_cast<R_xlen_t>(t->chunks.size()));
  for (size_t i = 0; i < t->chunks.size(); ++i) {
    cpp11::sexp array_xptr(
      arrow_owning_xptr<struct ArrowArray>("nanoarrow_array")
    );
    t->chunks[i].move(
      static_cast<struct ArrowArray*>(R_ExternalPtrAddr(array_xptr))
    );
    if (schema != R_NilValue) {
      R_SetExternalPtrTag(array_xptr, schema);
    }
    chunks[static_cast<R_xlen_t>(i)] = array_xptr;
  }
  cpp11::sexp message(
    t->code == NANOARROW_OK ? cpp11::sexp(Rf_ScalarString(NA_STRING))
                            : cpp11::sexp(cpp11::as_sexp(t->message))
  );
  using namespace cpp11::literals;
  return cpp11::writable::list(
    { "code"_nm = t->code,
      "message"_nm = message,
      "schema"_nm = schema,
      "chunks"_nm = chunks }
  );
}
