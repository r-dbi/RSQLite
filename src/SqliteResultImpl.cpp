#include <cpp11.hpp>
#include "pch.h"
#include "SqliteResultImpl.h"
#include "SqliteArrowChunkSink.h"
#include "SqliteDataFrame.h"
#include "DbColumnStorage.h"
#include "DbConnection.h"
#include "DbResult.h"
#include "MainThread.h"
#include "SqliteError.h"
#include "SqliteParamSource.h"
#include <cstdint>
#include <exception>
#include <stdexcept>

// An Arrow chunk that is read but not handed out yet, see fetch_arrow_chunk()
struct KeptArrowChunk {
  nanoarrow::UniqueArray array;
  nanoarrow::UniqueSchema schema;
  std::vector<ArrowCoercion> coercions;
};

// Construction ////////////////////////////////////////////////////////////////

SqliteResultImpl::SqliteResultImpl(
  const DbConnectionPtr& conn_,
  const std::string& sql,
  bool is_statement
)
    : conn(conn_->conn()),
      stmt(prepare(conn, sql)),
      cache(stmt),
      complete_(false),
      ready_(false),
      bind_started_(false),
      run_to_end_(
        is_statement && !sqlite3_stmt_readonly(stmt) &&
        sqlite3_stmt_isexplain(stmt) == 0
      ),
      rows_dropped_(false),
      nrows_(0),
      total_changes_start_(sqlite3_total_changes64(conn)),
      types_(get_initial_field_types(cache.ncols_)),
      with_alt_types_(conn_->with_alt_types()),
      check_utf8_(conn_->check_utf8()),
      error_kept_(false),
      bind_pending_(false),
      kept_error_code_(SQLITE_OK),
      fetch_kind_(FK_NONE),
      in_arrow_fetch_(false),
      executions_(0),
      arrow_max_bytes_(INT32_MAX),
      arrow_integers_(AI_INT64),
      arrow_failure_(AF_NONE),
      arrow_error_code_(SQLITE_OK),
      interrupt_after_rows_(0),
      pause_after_rows_(0) {
  try {
    if (cache.nparams_ == 0) {
      after_bind(true);
    }
  } catch (...) {
    sqlite3_finalize(stmt);
    stmt = NULL;
    throw;
  }
}

SqliteResultImpl::~SqliteResultImpl() {
  try {
    sqlite3_finalize(stmt);
  } catch (...) {}
}

// Cache ///////////////////////////////////////////////////////////////////////

SqliteResultImpl::_cache::_cache(sqlite3_stmt* stmt)
    : names_(get_column_names(stmt)),
      ncols_(names_.size()),
      nparams_(sqlite3_bind_parameter_count(stmt)) {}

std::vector<std::string> SqliteResultImpl::_cache::get_column_names(
  sqlite3_stmt* stmt
) {
  int ncols = sqlite3_column_count(stmt);

  std::vector<std::string> names;
  for (int j = 0; j < ncols; ++j) {
    names.push_back(sqlite3_column_name(stmt, j));
  }

  return names;
}

// We guess the correct R type for each column from the declared column type,
// if possible.  The type of the column can be amended as new values come in,
// but will be fixed after the first call to fetch().
std::vector<DATA_TYPE> SqliteResultImpl::get_initial_field_types(
  const size_t ncols
) {
  std::vector<DATA_TYPE> types(ncols);
  std::fill(types.begin(), types.end(), DT_UNKNOWN);
  return types;
}

sqlite3_stmt* SqliteResultImpl::prepare(sqlite3* conn, const std::string& sql) {
  sqlite3_stmt* stmt = NULL;

  const char* tail = NULL;

  std::unique_ptr<SqliteError> error;
  check_no_busy_unwind();
  {
    // See ConnectionMutex
    ConnectionMutex lock(conn);
    int rc = sqlite3_prepare_v2(
      conn,
      sql.c_str(),
      (int)std::min(sql.size() + 1, (size_t)INT_MAX),
      &stmt,
      &tail
    );
    if (rc != SQLITE_OK) {
      error.reset(new SqliteError(
        SqliteError::from_connection(sqlite3_errmsg(conn), conn, rc)
      ));
    }
  }
  // Preparing may wait for a lock, see continue_busy_unwind():
  // with SQLITE_BUSY, which leaves no statement
  continue_busy_unwind();
  if (error) {
    throw *error;
  }
  if (tail) {
    while (isspace(*tail)) {
      ++tail;
    }
    if (*tail) {
      cpp11::warning("Ignoring remaining part of query: %s", tail);
    }
  }

  return stmt;
}

void SqliteResultImpl::init(bool params_have_rows) {
  ready_ = true;
  bind_pending_ = false;
  nrows_ = 0;
  complete_ = !params_have_rows;
}

// Publics /////////////////////////////////////////////////////////////////////

void SqliteResultImpl::close() {}

// The rows of a kept Arrow chunk count once it is handed out,
// see fetch_arrow_chunk().
// An execution that a failure ended during an Arrow fetch isn't complete:
// its remaining rows can't be read, see read_into()
bool SqliteResultImpl::complete() const {
  return complete_ && arrow_chunks_.empty() && arrow_failure_ == AF_NONE;
}

int64_t SqliteResultImpl::n_rows_fetched() {
  int64_t n = nrows_;
  for (size_t i = 0; i < arrow_chunks_.size(); ++i) {
    n -= arrow_chunks_[i]->array->length;
  }
  return n;
}

// Before the first bind, NA_INTEGER,
// which result_rows_affected() returns as NA.
// Changes count from the latest bind, also if it failed.
int64_t SqliteResultImpl::n_rows_affected() {
  if (!ready_ && !bind_started_) {
    return NA_INTEGER;
  }
  return sqlite3_total_changes64(conn) - total_changes_start_;
}

void SqliteResultImpl::set_rows_fetched(int64_t n) {
  nrows_ = n;
}

void SqliteResultImpl::set_rows_affected(int64_t n) {
  total_changes_start_ = sqlite3_total_changes64(conn) - n;
}

void SqliteResultImpl::set_arrow_max_bytes(int64_t max_bytes) {
  arrow_max_bytes_ = max_bytes;
}

void SqliteResultImpl::set_interrupt_after_rows(int64_t n) {
  interrupt_after_rows_ = n;
}

void SqliteResultImpl::set_pause_after_rows(int64_t n) {
  pause_after_rows_ = n;
}

void SqliteResultImpl::bind(const cpp11::list& params) {
  check_param_count(params.size());
  // The source checks the types of the parameters
  // before the previous bind is dropped, as in bind_arrow()
  start_bind(new SqliteListParamSource(params));
}

void SqliteResultImpl::bind_arrow(
  struct ArrowArrayStream* stream,
  const std::vector<int>& indexes
) {
  check_param_count(static_cast<R_xlen_t>(indexes.size()));
  // The source checks the types of the parameters
  // before the previous bind is dropped,
  // so that a type that can't be bound leaves the result as it was
  start_bind(new SqliteArrowParamSource(stmt, stream, indexes));
}

void SqliteResultImpl::check_arrow_params(
  const struct ArrowSchema* schema,
  const std::vector<int>& indexes
) const {
  check_param_count(static_cast<R_xlen_t>(indexes.size()));
  SqliteArrowParamSource::check_types(stmt, schema, indexes);
}

// sqlite3_stmt_busy(): stepped, and neither done nor reset
bool SqliteResultImpl::other_statement_reading() const {
  for (sqlite3_stmt* s = sqlite3_next_stmt(conn, NULL); s != NULL;
       s = sqlite3_next_stmt(conn, s)) {
    if (s != stmt && sqlite3_stmt_busy(s)) {
      return true;
    }
  }
  return false;
}

void SqliteResultImpl::check_param_count(const R_xlen_t n) const {
  if (cache.nparams_ == 0) {
    cpp11::stop("Query does not require parameters.");
  }

  if (n != cache.nparams_) {
    cpp11::stop(
      "Query requires %i params; %i supplied.",
      cache.nparams_,
      static_cast<int>(n)
    );
  }
}

// Takes `params` over, and executes the statement for its first set
void SqliteResultImpl::start_bind(SqliteParamSource* params) {
  params_.reset(params);

  total_changes_start_ = sqlite3_total_changes64(conn);
  bind_started_ = true;

  // Until the first row is bound, the result counts as unbound,
  // so that a failed bind doesn't leave the previous binding's state behind.
  ready_ = false;
  complete_ = false;
  nrows_ = 0;

  // A new execution starts: the error and the Arrow chunks kept from the
  // previous one are dropped, and its first Arrow chunk decides the types anew
  error_kept_ = false;
  rows_dropped_ = false;
  kept_error_.clear();
  kept_error_code_ = SQLITE_OK;
  arrow_kinds_.clear();
  arrow_chunks_.clear();
  arrow_failure_ = AF_NONE;
  arrow_error_.clear();
  arrow_error_code_ = SQLITE_OK;
  interrupt_after_rows_ = 0;
  ++executions_;

  try {
    bool has_params = bind_row();
    after_bind(has_params);
  } catch (...) {
    // Parameters that fail to bind or to execute leave the result unbound,
    // whichever row fails:
    // fetching asks for a new bind instead of running them again,
    // dbHasCompleted() returns FALSE,
    // and dbGetRowsAffected() counts the changes since this bind
    params_.reset();
    ready_ = false;
    complete_ = false;
    nrows_ = 0;
    throw;
  }
}

cpp11::list SqliteResultImpl::fetch(const int n_max, FetchWarnings& warnings) {
  check_ready();

  // A fetch of no rows returns no row, as dbColumnInfo(),
  // and doesn't claim the result
  if (n_max != 0) {
    claim_fetch_kind(FK_DATA_FRAME);
    return fetch_rows(n_max, warnings);
  }
  return peek_first_row();
}

// The chunk is kept until fetch_arrow_chunk_warn() in R has raised
// the warnings about its values, see result_fetch_arrow_chunk():
// a warning made an error, as with options(warn = 2), a handler that exits,
// or a failure to build the warnings leaves the chunk for the next fetch,
// which returns it whole, whatever `n_max`.
// Until it is handed out, its rows don't count as fetched,
// and the result isn't complete.
void SqliteResultImpl::fetch_arrow_chunk(
  const int64_t n_max,
  const std::vector<ArrowColumnType>* requested
) {
  check_ready();
  // The failure of the execution comes first, before any check of the request:
  // only a result claimed for Arrow fetches has one
  if (arrow_chunks_.empty()) {
    raise_arrow_failure();
  }
  check_arrow_request(requested);
  claim_fetch_kind(FK_ARROW);
  if (!arrow_chunks_.empty()) {
    return;
  }

  // Allocated before rows are read, so that a failed allocation loses none
  std::unique_ptr<KeptArrowChunk> chunk(new KeptArrowChunk());
  arrow_chunks_.reserve(1);
  SqliteArrowChunkSink sink(
    stmt,
    n_max,
    with_alt_types_,
    arrow_integers_,
    arrow_max_bytes_,
    arrow_kinds_,
    requested
  );
  read_into(sink);
  sink.move_to(chunk->array.get(), chunk->schema.get());
  sink.append_coercions(chunk->coercions);
  arrow_chunks_.push_back(std::move(chunk));
}

const struct ArrowSchema* SqliteResultImpl::arrow_chunk_schema() const {
  return arrow_chunks_.front()->schema.get();
}

void SqliteResultImpl::take_arrow_chunk(
  struct ArrowArray* array,
  struct ArrowSchema* schema,
  std::vector<ArrowCoercion>& coercions
) {
  KeptArrowChunk& chunk = *arrow_chunks_.front();
  chunk.array.move(array);
  chunk.schema.move(schema);
  coercions.swap(chunk.coercions);
  arrow_chunks_.erase(arrow_chunks_.begin());
}

// A handler of the warnings can fetch again before the chunk comes back,
// and the chunk that comes back goes before the chunks kept meanwhile.
// If it binds, the chunk belongs to an earlier execution:
// it stays with its owner, which releases it.
// So it does if the allocation fails.
void SqliteResultImpl::keep_arrow_chunk(
  struct ArrowArray* array,
  struct ArrowSchema* schema,
  std::vector<ArrowCoercion>& coercions,
  const int64_t execution
) {
  if (execution != executions_) {
    return;
  }
  std::unique_ptr<KeptArrowChunk> chunk(new KeptArrowChunk());
  arrow_chunks_.reserve(arrow_chunks_.size() + 1);
  chunk->array.reset(array);
  chunk->schema.reset(schema);
  chunk->coercions.swap(coercions);
  arrow_chunks_.insert(arrow_chunks_.begin(), std::move(chunk));
}

int64_t SqliteResultImpl::executions() const {
  return executions_;
}

void SqliteResultImpl::read_params_to_end() {
  if (params_) {
    params_->read_to_end();
  }
}

// Neither with an SQLite built without its mutexes
// nor for a connection opened with SQLITE_OPEN_NOMUTEX
bool SqliteResultImpl::serialized() const {
  return sqlite3_threadsafe() == 1 && sqlite3_db_mutex(conn) != NULL;
}

// Raises the failure that ended the execution, if any, see read_into()
void SqliteResultImpl::raise_arrow_failure() const {
  switch (arrow_failure_) {
  case AF_NONE:
    return;
  case AF_SQLITE:
    throw SqliteError(arrow_error_, arrow_error_code_);
  case AF_INTERRUPT:
    throw ArrowFetchInterrupted();
  case AF_ERROR:
    throw std::runtime_error(arrow_error_);
  }
}

ArrowFetchInterrupted::ArrowFetchInterrupted()
    : std::runtime_error(
        "An interrupt has ended the Arrow fetches of this result."
      ) {}

ArrowFetchNeedsMainThread::ArrowFetchNeedsMainThread()
    : std::runtime_error(
        "Can't bind the next parameter set on a thread other than "
        "R's main thread. R's main thread can read on."
      ) {}

void SqliteResultImpl::claim_arrow_fetch(
  const std::vector<ArrowColumnType>* requested
) {
  check_ready();
  check_arrow_request(requested);
  claim_fetch_kind(FK_ARROW);
}

void SqliteResultImpl::claim_arrow_kind(const ARROW_INTEGERS integers) {
  claim_fetch_kind(FK_ARROW);
  arrow_integers_ = integers;
}

// Fails for the Arrow types that `requested` requests for the columns,
// unless it is NULL, if they aren't one for each column,
// or if the first chunk of the execution has fixed other types,
// see SqliteArrowColumn.h.
// A column of the kind AK_UNDECIDED requests no type:
// the first chunk decides it as without a request, and any type passes.
// The first chunk takes the requested types instead of deciding them,
// see SqliteArrowChunkSink.h: until a chunk is built,
// also after a fetch that failed, a request can ask for other types.
// The types of a later execution are decided anew, unless requested again.
// With `streams`, a stream of the execution exists that reads with the
// request `in_force` (NULL for none), which a first chunk of the stream
// will take: until a chunk has fixed the types, `requested` must be the same,
// so that the stream and the other fetches can't fix different types.
// Fails before the fetch claims the result:
// a refused request leaves the result as it was.
void SqliteResultImpl::check_arrow_request(
  const std::vector<ArrowColumnType>* requested,
  const std::vector<ArrowColumnType>* in_force,
  const bool streams
) const {
  if (requested == NULL) {
    return;
  }
  if (requested->size() != cache.ncols_) {
    const std::string columns = requested->size() == 1 ? " column" : " columns";
    throw ArrowRequestError(
      "The requested Arrow schema has " + std::to_string(requested->size()) +
      columns + ", the result has " + std::to_string(cache.ncols_) + "."
    );
  }
  if (!arrow_kinds_.empty()) {
    for (size_t j = 0; j < cache.ncols_; ++j) {
      const ArrowColumnType& type = (*requested)[j];
      if (type.kind != AK_UNDECIDED && type != arrow_kinds_[j]) {
        throw ArrowRequestError(
          "Can't request other Arrow types than those that the first chunk "
          "of this execution has fixed, as for column " +
          std::to_string(j + 1) + " (`" + cache.names_[j] + "`)."
        );
      }
    }
    return;
  }
  if (!streams) {
    return;
  }
  for (size_t j = 0; j < cache.ncols_; ++j) {
    const ArrowColumnType before = in_force != NULL && j < in_force->size()
                                     ? (*in_force)[j]
                                     : ArrowColumnType();
    if ((*requested)[j] != before) {
      throw ArrowRequestError(
        "Can't request other Arrow types than those of a stream of this "
        "execution, as for column " +
        std::to_string(j + 1) + " (`" + cache.names_[j] + "`)."
      );
    }
  }
}

cpp11::list SqliteResultImpl::get_column_info() {
  using namespace cpp11::literals;
  peek_first_row();

  cpp11::writable::strings names(cache.names_.size());
  auto it = cache.names_.begin();
  for (int i = 0; i < names.size(); i++, it++) {
    names[i] = *it;
  }

  cpp11::writable::strings types(cache.ncols_);
  for (size_t i = 0; i < cache.ncols_; i++) {
    switch (types_[i]) {
    case DT_DATE:
      types[i] = "Date";
      break;
    case DT_DATETIME:
      types[i] = "POSIXct";
      break;
    case DT_TIME:
      types[i] = "hms";
      break;
    default:
      types[i] =
        Rf_type2char(DbColumnStorage::sexptype_from_datatype(types_[i]));
      break;
    }
  }

  return cpp11::list({ "name"_nm = names, "type"_nm = types });
}

// Publics (custom) ////////////////////////////////////////////////////////////

cpp11::strings SqliteResultImpl::get_column_names() const {
  cpp11::writable::strings out(static_cast<R_xlen_t>(cache.ncols_));
  for (size_t j = 0; j < cache.ncols_; ++j) {
    out[static_cast<R_xlen_t>(j)] = cache.names_[j];
  }
  return out;
}

cpp11::strings SqliteResultImpl::get_placeholder_names() const {
  int n = sqlite3_bind_parameter_count(stmt);

  cpp11::writable::strings res(n);

  for (int i = 0; i < n; ++i) {
    const char* placeholder_name = sqlite3_bind_parameter_name(stmt, i + 1);
    if (placeholder_name == NULL) {
      placeholder_name = "";
    } else {
      ++placeholder_name;
    }
    res[i] = placeholder_name;
  }

  return res;
}

// Privates ////////////////////////////////////////////////////////////////////

// Binds the next parameter set of the latest bind, if any.
// A value that can't be bound fails like a step, with a SqliteError:
// the error of a later set is kept for the next fetch, see read_ahead().
bool SqliteResultImpl::bind_row() {
  if (!params_) {
    return false;
  }

  return params_->bind_next_row(stmt);
}

// A C++ exception, as on another thread, see read_into()
void SqliteResultImpl::check_ready() const {
  if (!ready_) {
    throw std::runtime_error("Query needs to be bound before fetching");
  }
}

// A result is fetched either as data frames or as Arrow arrays,
// whichever reads rows first, or an Arrow stream is created on it, not both.
// The claim holds for the life of the result, also across dbBind().
// It is made after the checks that the result can be fetched,
// and before the fetch reads a row,
// so that a refused fetch leaves the result as it was.
// A data-frame fetch claims the result also before its warnings,
// and keeps the claim when options(warn = 2) makes one an error.
// The error comes from abort_fetch_kind() in R, for its condition class.
void SqliteResultImpl::claim_fetch_kind(const FETCH_KIND kind) {
  if (fetch_kind_ == FK_NONE) {
    fetch_kind_ = kind;
    return;
  }
  if (fetch_kind_ == kind) {
    return;
  }
  cpp11::function abort_fetch_kind =
    cpp11::package("RSQLite")["abort_fetch_kind"];
  abort_fetch_kind(
    kind == FK_ARROW ? "Arrow arrays" : "a data frame",
    fetch_kind_ == FK_ARROW ? "Arrow arrays" : "a data frame"
  );
  // abort_fetch_kind() always raises an error; an unreachable fallback
  throw std::runtime_error("Can't mix kinds of fetches.");  // # nocov
}

void SqliteResultImpl::after_bind(bool params_have_rows) {
  init(params_have_rows);
  if (params_have_rows) {
    step();
  }
}

cpp11::list SqliteResultImpl::fetch_rows(
  const int n_max,
  FetchWarnings& warnings
) {
  SqliteDataFrameSink
    sink(stmt, cache.names_, n_max, types_, with_alt_types_, check_utf8_);

  if (complete_ && cache.ncols_ == 0) {
    // Through cpp11, so that an error made of it unwinds the C++ frames
    cpp11::warning(
      "%s",
      "`dbGetQuery()`, `dbSendQuery()` and `dbFetch()` should only be used "
      "with `SELECT` queries. Did you mean `dbExecute()`, `dbSendStatement()` "
      "or `dbGetRowsAffected()`?"
    );
  }
  if (rows_dropped_) {
    // Once per bind
    rows_dropped_ = false;
    cpp11::warning(
      "%s",
      "The rows of a statement sent with `dbSendStatement()` were discarded. "
      "Use `dbSendQuery()` or `dbGetQuery()` to fetch them."
    );
  }

  try {
    read_into(sink);
  } catch (const SqliteError&) {
    // The warnings about the values of the rows read before the error,
    // raised before it, see result_fetch()
    sink.take_warnings(warnings);
    throw;
  }
  sink.take_warnings(warnings);
  return sink.get_data();
}

void SqliteResultImpl::fetch_into(SqliteRowSink& sink) {
  check_ready();
  read_into(sink);
}

// fetch_into() after the check that the result is bound,
// which fetch() makes once for both of its paths
void SqliteResultImpl::read_into(SqliteRowSink& sink) {
  // Rows count as fetched once they are returned:
  // the rows of a data frame also in the condition of an SQLite error
  // that ends the fetch, not if their conversion fails.
  // The rows of an Arrow chunk are lost with any error, and don't count.
  int64_t n_fetched = 0;
  // An SQLite error of a step or the kept error,
  // raised after the sink has finished with the rows read before it
  bool failed = false;
  std::string error_message;
  int error_code = SQLITE_OK;
  cpp11::sexp error_rows;
  // Before anything changes, see step_done()
  if (bind_pending_ && !on_main_thread()) {
    throw ArrowFetchNeedsMainThread();
  }
  // No fetch runs inside another, see run_guarded() in DbResult.cpp
  in_arrow_fetch_ = fetch_kind_ == FK_ARROW;
  try {
    // An R error that R's API raises while values are read, such as a failed
    // allocation, longjmps instead of unwinding the C++ frames.
    // cpp11::unwind_protect() turns it into a cpp11::unwind_exception,
    // which the catch below sees and cpp11's entry point resumes.
    // A C++ exception must not leave through the C frames of R_UnwindProtect(),
    // so it is kept and thrown again after.
    // On a thread other than R's main thread, only an Arrow chunk is read,
    // whose sink calls no R, see SqliteArrowChunkSink.h,
    // and neither do the steps there, see check_interrupt() and step_done():
    // the body runs without cpp11::unwind_protect(), which calls R.
    // The R NULL that the sink returns from finish() calls no R either.
    std::exception_ptr cpp_error;
    auto body = [&] {
      try {
        sink.begin(cache.names_, types_);
        if (error_kept_) {
          // The step past the rows of the previous fetch failed:
          // this fetch has no rows
          failed = true;
          error_message = kept_error_;
          error_code = kept_error_code_;
        } else if (bind_pending_) {
          // On R's main thread, see step_done(): as the step would have
          bind_pending_ = false;
          if (bind_row()) {
            step();
          } else {
            complete_ = true;
          }
        }
        const int64_t interrupt_rows = interrupt_interval();
        while (!failed && !complete_ && !bind_pending_ &&
               sink.remaining() != 0 && sink.takes_row()) {
          sink.append();
          ++n_fetched;
          // For the tests only, see set_interrupt_after_rows()
          if (n_fetched == interrupt_after_rows_) {
            interrupt_after_rows_ = 0;
            check_interrupt(true);
          } else if (n_fetched % interrupt_rows == 0) {
            check_interrupt();
          }
          // For the tests only, see set_pause_after_rows()
          if (n_fetched == pause_after_rows_ && !on_main_thread()) {
            pause_after_rows_ = 0;
            pause_for_tests();
          }
          try {
            // The step past the last row of a full fetch only reads ahead
            if (sink.remaining() != 0) {
              step();
            } else {
              read_ahead();
            }
          } catch (const SqliteError& e) {
            // The row before the failed step is read and kept
            failed = true;
            error_message = e.what();
            error_code = e.extended_code();
          }
        }

        cpp11::sexp rows = sink.finish(failed);
        if (failed) {
          error_rows = rows;
        }
      } catch (...) {
        cpp_error = std::current_exception();
      }
    };
    if (on_main_thread()) {
      cpp11::unwind_protect(body);
    } else {
      body();
    }
    if (cpp_error) {
      std::rethrow_exception(cpp_error);
    }
    if (failed) {
      if (fetch_kind_ != FK_ARROW) {
        nrows_ += n_fetched;
      }
      throw SqliteError(error_message, error_code, std::move(error_rows));
    }
  } catch (...) {
    in_arrow_fetch_ = false;
    // An error that unwinds through the C++ frames of a fetch ends the
    // execution: a failed step or a kept error, an error that the sink
    // raises, such as a failed allocation, or an interrupt.
    // The sinks raise no warnings: they collect them for after the fetch.
    // Stepping again would silently restart a statement that failed,
    // and fetching again would convert the same value again
    // or go on after the rows of this fetch.
    // Resetting the statement ends it, so that it releases its read lock.
    // The statement is still there: a handler can't clear the result while
    // the fetch runs, see run_guarded() in DbResult.cpp.
    // Nothing here calls R's API: the error is still unwinding.
    //
    // The rows that an Arrow fetch read are lost with the failure:
    // so that no later Arrow fetch of the execution ends
    // as if the rows were complete, they all raise the failure again,
    // see fetch_arrow_chunk(), until a bind starts a new execution.
    // Data frame fetches return no more rows, as before.
    if (fetch_kind_ == FK_ARROW) {
      try {
        throw;
      } catch (const SqliteError& e) {
        arrow_failure_ = AF_SQLITE;
        arrow_error_ = e.what();
        arrow_error_code_ = e.extended_code();
      } catch (const ArrowFetchInterrupted&) {
        arrow_failure_ = AF_INTERRUPT;
      } catch (const std::exception& e) {
        arrow_failure_ = AF_ERROR;
        arrow_error_ = e.what();
      } catch (...) {
        // Such as an R error of a busy handler
        arrow_failure_ = AF_ERROR;
        arrow_error_ =
          "An R condition has ended the Arrow fetches of this result.";
      }
    }
    complete_ = true;
    error_kept_ = false;
    kept_error_.clear();
    kept_error_code_ = SQLITE_OK;
    sqlite3_reset(stmt);
    throw;
  }

  in_arrow_fetch_ = false;
  nrows_ += n_fetched;
}

// A failed step ends the execution for every caller, and its error,
// a SqliteError, reaches R at the entry point:
// stepping again would silently restart a statement that failed.
// Resetting the statement ends it, also for the first step in dbBind().
// A statement that writes and returns rows, such as INSERT ... RETURNING,
// stops on its first row; if it was sent with dbSendStatement(),
// no fetch reads its rows, so the first step runs it to the end instead,
// dropping the rows:
// every parameter set runs, an error of any of them is raised,
// and SQLite counts the changes, which it does when the statement finishes.
// The loop takes the next set as any step does,
// from the parameter source in step_done(), see bind_row().
// A PRAGMA that writes and returns a row also drops it,
// and dbFetch() warns about the rows dropped.
// A statement that only reads changes nothing, nor does EXPLAIN,
// and its rows are left to dbFetch() as before.
// An interrupt, see check_interrupt(), ends the execution like an error:
// it arrives as a C++ exception that unwinds through the catch below.
void SqliteResultImpl::step() {
  try {
    for (unsigned int n = 1;; ++n) {
      // TRUE: the next parameter set is bound
      if (!step_run()) {
        // On a row, past the last parameter set,
        // or before a set that R's main thread binds, see step_done()
        if (complete_ || !run_to_end_ || bind_pending_) {
          break;
        }
        rows_dropped_ = true;
      }
      if (n % interrupt_interval() == 0) {
        check_interrupt();
      }
    }
  } catch (...) {
    complete_ = true;
    sqlite3_reset(stmt);
    throw;
  }
}

namespace {

SEXP check_user_interrupt_body(void*) {
  R_CheckUserInterrupt();
  return R_NilValue;
}

SEXP return_condition(SEXP condition, void*) {
  return condition;
}

}  // namespace

// Checks for an interrupt, whose jump ends the execution, see read_into().
// A data frame fetch and a bind let the interrupt go on to R.
// An Arrow fetch stops on it with an ArrowFetchInterrupted,
// and on an R error that R raises while it processes events,
// such as the one of setTimeLimit(), with a std::runtime_error:
// R_tryCatch() tells the two apart, so that a stream reports each with
// its own code, see SqliteArrowStream.cpp.
// It costs some microseconds: a fetch calls it every interrupt_interval()
// rows, and a run of steps that return no row as often, see step().
// `simulate` makes the tests' interrupt of an Arrow fetch,
// see set_interrupt_after_rows(); a data frame fetch ignores it.
// On a thread other than R's main thread, which can't call R,
// only the tests' interrupt stops the fetch.
void SqliteResultImpl::check_interrupt(bool simulate) {
  if (!on_main_thread()) {
    if (simulate) {
      throw ArrowFetchInterrupted();
    }
    return;
  }
  if (!in_arrow_fetch_) {
    cpp11::check_user_interrupt();
    return;
  }
  if (simulate) {
    throw ArrowFetchInterrupted();
  }
  cpp11::writable::strings classes({ "interrupt", "error" });
  cpp11::sexp condition(cpp11::unwind_protect([&] {
    return R_tryCatch(
      check_user_interrupt_body,
      NULL,
      classes,
      return_condition,
      NULL,
      NULL,
      NULL
    );
  }));
  if (condition == R_NilValue) {
    return;
  }
  if (Rf_inherits(condition, "interrupt")) {
    throw ArrowFetchInterrupted();
  }
  cpp11::sexp message(cpp11::package("base")["conditionMessage"](condition));
  throw std::runtime_error(cpp11::as_cpp<std::string>(message));
}

// Arrow fetches check less often, as their rows cost less
unsigned int SqliteResultImpl::interrupt_interval() const {
  return in_arrow_fetch_ ? 16384 : 1024;
}

// Steps past the last row of a full fetch.
// This step only tells whether the result is complete,
// and finishes the statement if it is, so that it releases its locks.
// For a read-only statement,
// an error is kept for the next fetch instead of costing the rows of this one;
// SQLite's message and result code are saved now,
// before later calls overwrite them.
// A statement that writes raises the error at once:
// this step may commit the write or run the next parameter set,
// and a kept error that no fetch raises would lose the failure.
// An interrupt, see check_interrupt(),
// isn't kept: it ends the fetch, which completes the result, see read_into().
void SqliteResultImpl::read_ahead() {
  try {
    for (unsigned int n = 1; step_run(); ++n) {
      if (n % interrupt_interval() == 0) {
        check_interrupt();
      }
    }
  } catch (const SqliteError& e) {
    if (!sqlite3_stmt_readonly(stmt)) {
      throw;
    }
    error_kept_ = true;
    kept_error_ = e.what();
    kept_error_code_ = e.extended_code();
    // The next fetch raises the error, which completes the result:
    // until then, dbHasCompleted() stays FALSE,
    // also for a value SQLite refused to bind.
    complete_ = false;
  }
}

// The connection's mutex is held from the step until its error is read,
// see ConnectionMutex.
// A jump out of an R busy handler goes on once the step has returned,
// see continue_busy_unwind().
bool SqliteResultImpl::step_run() {
  int rc;
  std::unique_ptr<SqliteError> error;
  check_no_busy_unwind();
  {
    ConnectionMutex lock(conn);
    rc = sqlite3_step(stmt);
    if (rc != SQLITE_DONE && rc != SQLITE_ROW) {
      error.reset(new SqliteError(
        SqliteError::from_connection(sqlite3_errmsg(conn), conn, rc)
      ));
    }
  }
  continue_busy_unwind();
  if (error) {
    throw *error;
  }

  // On a row, or done
  if (rc == SQLITE_DONE) {
    return step_done();
  }
  return false;
}

// On a thread other than R's main thread, where an Arrow stream is read,
// a parameter set whose values are R objects, or that needs the next array
// of an Arrow stream, which may call R, isn't bound:
// the fetch ends with the rows read before, and the next one on that thread
// fails with ArrowFetchNeedsMainThread, see read_into(),
// until one on R's main thread binds the set and reads on.
bool SqliteResultImpl::step_done() {
  if (params_ && !on_main_thread() && params_->next_row_calls_r()) {
    bind_pending_ = true;
    return false;
  }
  bool more_params = bind_row();

  if (!more_params) {
    complete_ = true;
  }

  return more_params;
}

cpp11::list SqliteResultImpl::peek_first_row() {
  // Stays empty: no value is read
  FetchWarnings value_warnings;
  SqliteDataFrame data(
    stmt,
    cache.names_,
    1,
    types_,
    with_alt_types_,
    check_utf8_,
    &value_warnings
  );

  // Before a bind, after a failed bind, and after a failed step,
  // the statement is on no row:
  // the kept error is left for the next fetch that reads rows.
  const bool has_row = ready_ && !complete_ && !error_kept_ && !bind_pending_;
  return data.peek_data(types_, has_row);
}

// Throws a C++ exception rather than an R error:
// the entry point raises it as an RSQLite_error condition.
void SqliteResultImpl::raise_sqlite_exception(sqlite3* conn, int rc) {
  throw SqliteError::from_connection(sqlite3_errmsg(conn), conn, rc);
}
