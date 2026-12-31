#include "pch.h"
#include "SqliteArrowChunkSink.h"
#include <stdexcept>

SqliteArrowChunkSink::SqliteArrowChunkSink(
  sqlite3_stmt* stmt_,
  const int64_t n_max_
)
    : stmt(stmt_), n_max(n_max_), n(0) {}

// The column types of the result are those of the data-frame fetches,
// which an Arrow chunk doesn't use
void SqliteArrowChunkSink::begin(
  const std::vector<std::string>& names,
  const std::vector<DATA_TYPE>&
) {
  columns.clear();
  columns.reserve(names.size());
  for (size_t j = 0; j < names.size(); ++j) {
    Column column;
    column.name = names[j];
    column.is_int64 = false;
    columns.push_back(std::move(column));
  }
}

void SqliteArrowChunkSink::append() {
  for (size_t j = 0; j < columns.size(); ++j) {
    Column& column = columns[j];
    const int column_type = sqlite3_column_type(stmt, static_cast<int>(j));
    switch (column_type) {
    case SQLITE_NULL:
      if (column.is_int64) {
        check_arrow(
          ArrowArrayAppendNull(column.array.get(), 1),
          "Can't append to Arrow array"
        );
      }
      break;

    case SQLITE_INTEGER:
      if (!column.is_int64) {
        start_int64(column);
      }
      check_arrow(
        ArrowArrayAppendInt(
          column.array.get(),
          sqlite3_column_int64(stmt, static_cast<int>(j))
        ),
        "Can't append to Arrow array"
      );
      break;

    default:
      stop_unsupported(column, column_type);
    }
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
    Column& column = columns[j];
    // A column of NULL values only
    if (!column.is_int64) {
      check_arrow(
        ArrowArrayInitFromType(column.array.get(), NANOARROW_TYPE_NA),
        "Can't allocate Arrow array"
      );
      check_arrow(
        ArrowArrayStartAppending(column.array.get()),
        "Can't allocate Arrow array"
      );
      check_arrow(
        ArrowArrayAppendNull(column.array.get(), n),
        "Can't append to Arrow array"
      );
    }

    struct ArrowSchema* child = schema->children[j];
    check_arrow(
      ArrowSchemaSetType(
        child,
        column.is_int64 ? NANOARROW_TYPE_INT64 : NANOARROW_TYPE_NA
      ),
      "Can't set Arrow type"
    );
    check_arrow(
      ArrowSchemaSetName(child, column.name.c_str()),
      "Can't set Arrow name"
    );

    column.array.move(array->children[j]);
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

  out_array = std::move(array);
  out_schema = std::move(schema);
  return R_NilValue;
}

void SqliteArrowChunkSink::move_to(
  struct ArrowArray* array,
  struct ArrowSchema* schema
) {
  out_array.move(array);
  out_schema.move(schema);
}

// Privates ////////////////////////////////////////////////////////////////////

// Starts the int64 array of a column at its first integer:
// the rows before it were NULL
void SqliteArrowChunkSink::start_int64(Column& column) {
  check_arrow(
    ArrowArrayInitFromType(column.array.get(), NANOARROW_TYPE_INT64),
    "Can't allocate Arrow array"
  );
  check_arrow(
    ArrowArrayStartAppending(column.array.get()),
    "Can't allocate Arrow array"
  );
  check_arrow(
    ArrowArrayAppendNull(column.array.get(), n),
    "Can't append to Arrow array"
  );
  column.is_int64 = true;
}

void SqliteArrowChunkSink::stop_unsupported(
  const Column& column,
  const int column_type
) const {
  const char* type = column_type == SQLITE_FLOAT  ? "real"
                     : column_type == SQLITE_TEXT ? "text"
                                                  : "blob";
  throw std::runtime_error(
    "Column `" + column.name + "`: Arrow arrays of " + type +
    " values are not supported yet."
  );
}
