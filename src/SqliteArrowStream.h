#ifndef RSQLITE_SQLITEARROWSTREAM_H
#define RSQLITE_SQLITEARROWSTREAM_H

#include <cpp11/sexp.hpp>
#include <cstdint>
#include <vector>
#include "DbResult.h"
#include "SqliteArrowCoercion.h"
#include "SqliteArrowKind.h"

struct ArrowArrayStream;

// Fills `stream`, whose release callback is NULL,
// with an Arrow array stream over the rows of the current execution
// of `result`, in chunks of at most `n_max` rows, all of them if negative,
// see SqliteArrowStream.cpp,
// with the column types that `requested` requests unless NULL,
// see SqliteResultImpl::request_arrow_kinds()
void init_arrow_stream(
  struct ArrowArrayStream* stream,
  const DbResultPtr& result,
  int64_t n_max,
  const std::vector<ARROW_KIND>* requested
);

// Deletes the streams released on a thread other than R's main thread,
// see stream_release() in SqliteArrowStream.cpp; on R's main thread only
void release_deferred_arrow_streams();

// The values that the column types changed in a chunk, as a list for
// warn_coercions() in R, or NULL; defined in result.cpp
cpp11::sexp coercions_as_list(const std::vector<ArrowCoercion>& coercions);

#endif  // RSQLITE_SQLITEARROWSTREAM_H
