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
// see SqliteResultImpl::check_arrow_request()
void init_arrow_stream(
  struct ArrowArrayStream* stream,
  const DbResultPtr& result,
  int64_t n_max,
  const std::vector<ArrowColumnType>* requested
);

// Drops the shares of results that Arrow streams dropped on a thread
// other than R's main thread, see drop_share() in SqliteArrowStream.cpp;
// on R's main thread only.
// With `orphans`, it appends the warnings that the connections of these
// results keep for results that R no longer holds, and they forget them.
void release_deferred_arrow_streams(
  std::vector<ArrowCoercion>* orphans = NULL
);

// The values that the column types changed in a chunk, as a list for
// warn_coercions() in R, or NULL; defined in result.cpp
cpp11::sexp coercions_as_list(const std::vector<ArrowCoercion>& coercions);

#endif  // RSQLITE_SQLITEARROWSTREAM_H
