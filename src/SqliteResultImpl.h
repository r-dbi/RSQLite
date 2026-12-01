#ifndef RSQLITE_SQLITERESULTIMPL_H
#define RSQLITE_SQLITERESULTIMPL_H

#include <cpp11.hpp>
#include <boost/noncopyable.hpp>
#include <boost/scoped_ptr.hpp>
#include <boost/shared_ptr.hpp>
#include <memory>
#include <string>
#include <vector>
#include "sqlite3-cpp.h"
#include "DbColumnDataType.h"
#include "DbFetchWarnings.h"
#include "SqliteArrowCoercion.h"
#include "SqliteArrowKind.h"

class DbConnection;
typedef boost::shared_ptr<DbConnection> DbConnectionPtr;
class SqliteParamSource;
class SqliteRowSink;
// Declared only, so that the files that include this header
// don't compile the nanoarrow headers
struct ArrowArray;
struct ArrowSchema;
struct ArrowArrayStream;
struct KeptArrowChunk;

// How the rows of a result are fetched,
// see SqliteResultImpl::claim_fetch_kind()
enum FETCH_KIND { FK_NONE, FK_DATA_FRAME, FK_ARROW };

// The kind of failure that ended an execution claimed for Arrow fetches
enum ARROW_FAILURE {
  AF_NONE,
  // A SqliteError, raised again as one
  AF_SQLITE,
  // An interrupt, see check_interrupt()
  AF_INTERRUPT,
  // Another error, raised again as a std::runtime_error
  AF_ERROR
};

class SqliteResultImpl : public boost::noncopyable {
private:
  // Wrapped pointer
  sqlite3* conn;
  sqlite3_stmt* stmt;

  // Cache
  struct _cache {
    const std::vector<std::string> names_;
    const size_t ncols_;
    const int nparams_;

    _cache(sqlite3_stmt* stmt);

    static std::vector<std::string> get_column_names(sqlite3_stmt* stmt);
  } cache;

  // State
  bool complete_;
  bool ready_;
  // Set once a bind has started, also if it failed: see n_rows_affected()
  bool bind_started_;
  // A statement that writes, sent with dbSendStatement():
  // each execution runs to the end, see step()
  const bool run_to_end_;
  // Set once such an execution has dropped a row, see fetch_rows()
  bool rows_dropped_;
  // 64 bits: a result read in chunks can pass INT_MAX rows,
  // and a statement can change as many
  int64_t nrows_;
  int64_t total_changes_start_;
  // The parameter sets of the latest bind, see bind_row()
  boost::scoped_ptr<SqliteParamSource> params_;
  std::vector<DATA_TYPE> types_;
  bool with_alt_types_;
  bool check_utf8_;
  // The error of the step past the last row of a full fetch,
  // kept for the next fetch with SQLite's extended result code:
  // see read_ahead()
  bool error_kept_;
  // Set when a step on a thread other than R's main thread has finished
  // a parameter set, and R's main thread is to bind the next one,
  // see step_done()
  bool bind_pending_;
  std::string kept_error_;
  int kept_error_code_;
  // The kind of fetch that claimed the result, FK_NONE until one does
  FETCH_KIND fetch_kind_;
  // Set while an Arrow fetch reads rows, see check_interrupt():
  // a bind of a result claimed for Arrow fetches checks as any other
  bool in_arrow_fetch_;
  // The Arrow types of the columns, fixed by the first Arrow chunk
  // of an execution and empty until then, see SqliteArrowChunkSink.h.
  std::vector<ArrowColumnType> arrow_kinds_;
  // The Arrow chunks read but not handed out yet, in the order of their rows,
  // see fetch_arrow_chunk(): their rows don't count as fetched until then
  std::vector<std::unique_ptr<KeptArrowChunk> > arrow_chunks_;
  // The binds so far, which tell an execution from the next one,
  // see keep_arrow_chunk()
  int64_t executions_;
  // The most bytes of text or blobs in a utf8 or binary column of a chunk,
  // the 2^31 - 1 that their 32-bit offsets address unless a test lowers them
  int64_t arrow_max_bytes_;
  // How the first Arrow chunk of an execution types a column of integers,
  // set by claim_arrow_kind()
  ARROW_INTEGERS arrow_integers_;
  // The failure that ended an execution claimed for Arrow fetches,
  // which its later Arrow fetches raise again, see read_into()
  ARROW_FAILURE arrow_failure_;
  std::string arrow_error_;
  int arrow_error_code_;
  // For the tests: the row of the next Arrow fetch after which an interrupt
  // is simulated, none if 0, see check_interrupt()
  int64_t interrupt_after_rows_;
  // For the tests: the row of the next Arrow fetch on a thread other than
  // R's main thread after which it pauses, none if 0, see pause_for_tests()
  int64_t pause_after_rows_;

public:
  SqliteResultImpl(
    const DbConnectionPtr& conn_,
    const std::string& sql,
    bool is_statement
  );
  ~SqliteResultImpl();

private:
  static sqlite3_stmt* prepare(sqlite3* conn, const std::string& sql);
  static std::vector<DATA_TYPE> get_initial_field_types(const size_t ncols);
  void init(bool params_have_rows);

public:
  void close();
  bool complete() const;
  int64_t n_rows_fetched();
  int64_t n_rows_affected();
  // For the tests
  void set_rows_fetched(int64_t n);
  void set_rows_affected(int64_t n);
  void set_arrow_max_bytes(int64_t max_bytes);
  // For the tests, see interrupt_after_rows_
  void set_interrupt_after_rows(int64_t n);
  // For the tests, see pause_after_rows_
  void set_pause_after_rows(int64_t n);
  void bind(const cpp11::list& params);
  // Binds the rows of an Arrow array stream of struct arrays,
  // taking child `indexes[k]` for placeholder k + 1,
  // see SqliteArrowParamSource
  void bind_arrow(
    struct ArrowArrayStream* stream,
    const std::vector<int>& indexes
  );
  // The checks of bind_arrow() that need only the stream's schema:
  // the number and the types of the parameters
  void check_arrow_params(
    const struct ArrowSchema* schema,
    const std::vector<int>& indexes
  ) const;
  // Whether another statement of the connection is in the middle
  // of reading its rows
  bool other_statement_reading() const;
  // Moves the warnings about the values to `warnings`,
  // for the caller to raise once the fetch has returned,
  // see SqliteDataFrameSink
  cpp11::list fetch(const int n_max, FetchWarnings& warnings);
  // Reads at most `n_max` rows, all of them if negative,
  // into a struct array and its schema, see SqliteArrowChunkSink.h,
  // and keeps them as the next chunk until take_arrow_chunk() hands it out.
  // A chunk that is kept already is the next one: no rows are read.
  // `requested`, unless NULL, requests the types of the columns,
  // see check_arrow_request().
  void fetch_arrow_chunk(
    int64_t n_max,
    const std::vector<ArrowColumnType>* requested = NULL
  );
  // The schema of the next chunk, after fetch_arrow_chunk()
  const struct ArrowSchema* arrow_chunk_schema() const;
  // Moves the next chunk to `array` and `schema`, after fetch_arrow_chunk(),
  // and the values that its column types changed to `coercions`
  void take_arrow_chunk(
    struct ArrowArray* array,
    struct ArrowSchema* schema,
    std::vector<ArrowCoercion>& coercions
  );
  // Takes back a chunk that take_arrow_chunk() has handed out
  // during the execution `execution`, see executions(),
  // as the next chunk, unless a new execution has started since.
  // `coercions` holds the values still to report, none once they are reported:
  // a chunk reports them once.
  void keep_arrow_chunk(
    struct ArrowArray* array,
    struct ArrowSchema* schema,
    std::vector<ArrowCoercion>& coercions,
    int64_t execution
  );
  int64_t executions() const;
  // Whether SQLite serializes the calls on the connection with its mutex,
  // which a read on another thread needs, see SqliteArrowStream.cpp
  bool serialized() const;
  // See SqliteParamSource::read_to_end()
  void read_params_to_end();
  // Claims the result for Arrow fetches before any is made,
  // as an Arrow stream does when it is created, see SqliteArrowStream.cpp,
  // checking the types that `requested` requests unless NULL,
  // see check_arrow_request(); the fetches pass them on
  void claim_arrow_fetch(const std::vector<ArrowColumnType>* requested = NULL);
  // Claims the result for Arrow fetches without the checks of a fetch,
  // also before it is bound, as dbSendQueryArrow() does,
  // whose fetches type integers by `integers`, see ARROW_INTEGERS
  void claim_arrow_kind(ARROW_INTEGERS integers);
  // Fails for a request of types that don't fit the result,
  // without claiming it, see the definition
  void check_arrow_request(
    const std::vector<ArrowColumnType>* requested,
    const std::vector<ArrowColumnType>* in_force = NULL,
    bool streams = false
  ) const;
  // Reads rows into `sink` until it has enough or the result is complete,
  // see SqliteRowSink.h.
  // For the tests only, see result_fetch_declining()
  void fetch_into(SqliteRowSink& sink);

  cpp11::list get_column_info();

public:
  cpp11::strings get_placeholder_names() const;
  // The names of the columns, without reading a row
  cpp11::strings get_column_names() const;

private:
  void check_param_count(R_xlen_t n) const;
  void start_bind(SqliteParamSource* params);
  bool bind_row();
  void after_bind(bool params_have_rows);

  void check_ready() const;
  void claim_fetch_kind(FETCH_KIND kind);
  cpp11::list fetch_rows(int n_max, FetchWarnings& warnings);
  void read_into(SqliteRowSink& sink);
  void step();
  void read_ahead();
  bool step_run();
  bool step_done();
  void check_interrupt(bool simulate = false);
  unsigned int interrupt_interval() const;
  void raise_arrow_failure() const;
  cpp11::list peek_first_row();

private:
  NORET static void raise_sqlite_exception(sqlite3* conn, int rc);
};

#endif  // RSQLITE_SQLITERESULTIMPL_H
