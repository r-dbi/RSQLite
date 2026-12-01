#ifndef RSQLITE_SQLITEARROWCOERCION_H
#define RSQLITE_SQLITEARROWCOERCION_H

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// What a column of an Arrow chunk did to a value
// that its Arrow type doesn't hold as it is, see SqliteArrowColumn.h.
// coercions_as_list() in result.cpp names them for R in this order.
enum COERCION_KIND {
  // Read as another storage class, as SQLite converts it,
  // such as text in an int64 column
  CK_CONVERTED,
  // An integer in a double or float column that its type doesn't hold
  // exactly, or a real with a fraction of a second that a time, timestamp
  // or duration in seconds or milliseconds rounds to its unit
  CK_ROUNDED,
  // A real with a fraction in an integer or bool column,
  // or text whose digits a time, timestamp or duration in seconds
  // or milliseconds drops
  CK_TRUNCATED,
  // NULL: beyond the range of the type
  CK_OUT_OF_RANGE,
  // NULL: text or a blob in a utf8 column that isn't valid UTF-8
  // or holds a NUL byte
  CK_INVALID_UTF8,
  // NULL: text that doesn't parse, or a blob, in a date or time column
  CK_UNPARSABLE,
  // NULL: a value in a column of the null type
  CK_NULL_TYPE,
  CK_COUNT
};

// The values of one kind in one column of a chunk,
// handed to R once the chunk is complete
struct ArrowCoercion {
  std::string column;
  // The Arrow type of the column, such as "int64"
  std::string type;
  COERCION_KIND kind;
  // The storage classes of the values, as a bit set of 1 << SQLITE_INTEGER
  // and so on
  unsigned classes;
  int64_t count;
};

// The counts of the values that a column of a chunk changed, by kind,
// and their storage classes.
// Recording calls no R API, so that nothing is raised while a chunk is built.
class CoercionLog {
  int64_t counts[CK_COUNT];
  unsigned classes[CK_COUNT];

public:
  CoercionLog() {
    clear();
  }

  void record(const COERCION_KIND kind, const int column_type) {
    ++counts[kind];
    classes[kind] |= 1u << column_type;
  }

  // Adds the values of `other`, all of them as `kind`
  void add_as(const CoercionLog& other, const COERCION_KIND kind) {
    for (int k = 0; k < CK_COUNT; ++k) {
      counts[kind] += other.counts[k];
      if (other.counts[k] > 0) {
        classes[kind] |= other.classes[k];
      }
    }
  }

  // Adds the values of `other` by their kinds
  void add(const CoercionLog& other) {
    for (int k = 0; k < CK_COUNT; ++k) {
      counts[k] += other.counts[k];
      classes[k] |= other.classes[k];
    }
  }

  void clear() {
    for (int k = 0; k < CK_COUNT; ++k) {
      counts[k] = 0;
      classes[k] = 0;
    }
  }

  // Appends one entry for each kind with values to `out`
  void append_to(
    std::vector<ArrowCoercion>& out,
    const std::string& column,
    const char* type
  ) const {
    for (int k = 0; k < CK_COUNT; ++k) {
      if (counts[k] == 0) {
        continue;
      }
      ArrowCoercion entry;
      entry.column = column;
      entry.type = type;
      entry.kind = static_cast<COERCION_KIND>(k);
      entry.classes = classes[k];
      entry.count = counts[k];
      out.push_back(entry);
    }
  }
};

// The values that the column types changed in Arrow chunks
// that a stream read on another thread from a result that R no longer holds,
// as from dbGetQueryArrow(), see DbResult::add_thread_coercions(),
// kept for R's main thread under a mutex, as any thread may add them.
// Shared by a connection and the Arrow streams of its results,
// so that the release of a stream finds them after the connection is gone,
// see SqliteArrowStream.cpp.
class ArrowWarningQueue {
  std::mutex mutex_;
  std::vector<ArrowCoercion> coercions_;

public:
  void add(std::vector<ArrowCoercion>& coercions) {
    std::lock_guard<std::mutex> lock(mutex_);
    coercions_.insert(coercions_.end(), coercions.begin(), coercions.end());
    coercions.clear();
  }

  // Appends them to `out`, and forgets them
  void take(std::vector<ArrowCoercion>& out) {
    std::lock_guard<std::mutex> lock(mutex_);
    out.insert(out.end(), coercions_.begin(), coercions_.end());
    coercions_.clear();
  }
};
typedef std::shared_ptr<ArrowWarningQueue> ArrowWarningQueuePtr;

#endif  // RSQLITE_SQLITEARROWCOERCION_H
