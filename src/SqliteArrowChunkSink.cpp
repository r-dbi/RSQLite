#include "pch.h"
#include "SqliteArrowChunkSink.h"

SqliteArrowChunkSink::SqliteArrowChunkSink(
  sqlite3_stmt* stmt_,
  const int64_t n_max_,
  const bool with_alt_types_,
  const ARROW_INTEGERS integers_,
  const int64_t max_bytes_,
  std::vector<ArrowColumnType>& kinds_,
  const std::vector<ArrowColumnType>* requested_
)
    : stmt(stmt_),
      n_max(n_max_),
      with_alt_types(with_alt_types_),
      integers(integers_),
      max_bytes(max_bytes_),
      n(0),
      kinds(kinds_),
      requested(requested_) {}

// The column types of the result are those of the data-frame fetches,
// which an Arrow chunk doesn't use
void SqliteArrowChunkSink::begin(
  const std::vector<std::string>& names,
  const std::vector<DATA_TYPE>&
) {
  columns.clear();
  columns.reserve(names.size());
  for (size_t j = 0; j < names.size(); ++j) {
    columns.emplace_back(
      stmt,
      static_cast<int>(j),
      names[j],
      !kinds.empty()      ? kinds[j]
      : requested != NULL ? (*requested)[j]
                          : ArrowColumnType(),
      with_alt_types,
      integers
    );
  }
}

bool SqliteArrowChunkSink::takes_row() {
  for (size_t j = 0; j < columns.size(); ++j) {
    if (!columns[j].fits(max_bytes)) {
      // With no rows before it, no chunk can take the value
      if (n == 0) {
        columns[j].stop_too_long(max_bytes);
      }
      return false;
    }
  }
  return true;
}

void SqliteArrowChunkSink::append() {
  for (size_t j = 0; j < columns.size(); ++j) {
    columns[j].append();
  }
  ++n;
}

int64_t SqliteArrowChunkSink::remaining() const {
  if (n_max < 0) {
    return -1;
  }
  return n_max - n;
}

cpp11::sexp SqliteArrowChunkSink::finish(const bool failed) {
  if (failed) {
    return R_NilValue;
  }

  const int64_t ncols = static_cast<int64_t>(columns.size());

  nanoarrow::UniqueSchema schema;
  ArrowSchemaInit(schema.get());
  check_arrow(
    ArrowSchemaSetTypeStruct(schema.get(), ncols),
    "Can't allocate Arrow schema"
  );

  nanoarrow::UniqueArray array;
  check_arrow(
    ArrowArrayInitFromType(array.get(), NANOARROW_TYPE_STRUCT),
    "Can't allocate Arrow array"
  );
  check_arrow(
    ArrowArrayAllocateChildren(array.get(), ncols),
    "Can't allocate Arrow array"
  );

  for (size_t j = 0; j < columns.size(); ++j) {
    SqliteArrowColumn& column = columns[j];
    column.finish();
    column.set_schema(schema->children[j]);
    column.move_to(array->children[j]);
  }
  array->length = n;
  array->null_count = 0;

  struct ArrowError error;
  ArrowErrorInit(&error);
  check_arrow(
    ArrowArrayFinishBuildingDefault(array.get(), &error),
    "Can't finish Arrow array",
    &error
  );

  // The first chunk of the execution fixes the types,
  // all of them or none if the allocation fails
  if (kinds.empty()) {
    std::vector<ArrowColumnType> fixed;
    fixed.reserve(columns.size());
    for (size_t j = 0; j < columns.size(); ++j) {
      fixed.push_back(columns[j].get_type());
    }
    kinds.swap(fixed);
  }

  out_array = std::move(array);
  out_schema = std::move(schema);
  // The caller takes the chunk with move_to(), not as R rows
  return R_NilValue;
}

void SqliteArrowChunkSink::append_coercions(
  std::vector<ArrowCoercion>& out
) const {
  for (size_t j = 0; j < columns.size(); ++j) {
    columns[j].append_coercions(out);
  }
}

void SqliteArrowChunkSink::move_to(
  struct ArrowArray* array,
  struct ArrowSchema* schema
) {
  out_array.move(array);
  out_schema.move(schema);
}
