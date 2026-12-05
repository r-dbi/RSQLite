#include "pch.h"
#include "DbColumnDataSource.h"
#include <limits>

DbColumnDataSource::DbColumnDataSource(const int j_) : j(j_) {}

DbColumnDataSource::~DbColumnDataSource() {}

int64_t DbColumnDataSource::get_n_invalid_strings() const {
  return 0;
}

bool DbColumnDataSource::needs_64_bit(const int64_t ret) {
  // The smallest 32-bit integer is NA_integer_ in R.
  return ret <= std::numeric_limits<int32_t>::min() ||
         ret > std::numeric_limits<int32_t>::max();
}

int DbColumnDataSource::get_j() const {
  return j;
}
