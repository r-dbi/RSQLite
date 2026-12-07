#ifndef RSQLITE_SQLITEARROWKIND_H
#define RSQLITE_SQLITEARROWKIND_H

// The Arrow type of a result column, see SqliteArrowColumn.h.
// Apart from that header, so that SqliteResultImpl.h can keep the types
// that the first chunk of an execution fixes
// without compiling the nanoarrow headers.
enum ARROW_KIND {
  AK_UNDECIDED,
  AK_NA,
  AK_INT64,
  AK_DOUBLE,
  AK_STRING,
  AK_BINARY,
  AK_DATE32,
  AK_TIME64,
  AK_TIMESTAMP
};

#endif  // RSQLITE_SQLITEARROWKIND_H
