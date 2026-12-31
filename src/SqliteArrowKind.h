#ifndef RSQLITE_SQLITEARROWKIND_H
#define RSQLITE_SQLITEARROWKIND_H

// The Arrow type of a result column, see SqliteArrowColumn.h.
// Apart from that header, so that SqliteResultImpl.h can keep the types
// that the first chunk of an execution fixes, or that a fetch requests,
// without compiling the nanoarrow headers.
// The first chunk decides only some of them, the others must be requested.
enum ARROW_KIND {
  AK_UNDECIDED,
  AK_NA,
  AK_BOOL,
  AK_INT8,
  AK_INT16,
  AK_INT32,
  AK_INT64,
  AK_UINT8,
  AK_UINT16,
  AK_UINT32,
  AK_UINT64,
  AK_FLOAT,
  AK_DOUBLE,
  AK_STRING,
  AK_BINARY,
  AK_DATE32,
  AK_TIME64,
  AK_TIMESTAMP
};

#endif  // RSQLITE_SQLITEARROWKIND_H
