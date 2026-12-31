#include "pch.h"
#include "SqliteResult.h"
#include "SqliteResultImpl.h"

// Construction ////////////////////////////////////////////////////////////////

SqliteResult::SqliteResult(
  const DbConnectionPtr& pConn,
  const std::string& sql,
  bool is_statement
)
    : DbResult(pConn) {
  impl.reset(new DbResultImpl(pConn, sql, is_statement));
}

DbResult* SqliteResult::create_and_send_query(
  const DbConnectionPtr& con,
  const std::string& sql,
  bool is_statement
) {
  return new SqliteResult(con, sql, is_statement);
}

// Publics /////////////////////////////////////////////////////////////////////

cpp11::strings SqliteResult::get_placeholder_names() const {
  return impl->get_placeholder_names();
}

cpp11::strings SqliteResult::get_column_names() const {
  return impl->get_column_names();
}

void SqliteResult::set_rows_fetched(int64_t n) {
  impl->set_rows_fetched(n);
}

void SqliteResult::set_rows_affected(int64_t n) {
  impl->set_rows_affected(n);
}

void SqliteResult::set_arrow_max_bytes(int64_t max_bytes) {
  impl->set_arrow_max_bytes(max_bytes);
}

void SqliteResult::set_interrupt_after_rows(int64_t n) {
  impl->set_interrupt_after_rows(n);
}

void SqliteResult::set_pause_after_rows(int64_t n) {
  impl->set_pause_after_rows(n);
}
