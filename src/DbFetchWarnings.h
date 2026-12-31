#ifndef DB_FETCHWARNINGS_H
#define DB_FETCHWARNINGS_H

#include <cstdint>
#include <string>
#include <vector>

// The warnings of a data frame fetch, about its values and its columns,
// which result_fetch() raises once the fetch has returned,
// as runs of the same message in the order they arose:
// a message that repeats for many values in a row takes one entry,
// and is raised as many times.
struct FetchWarning {
  std::string message;
  int64_t count;
};

typedef std::vector<FetchWarning> FetchWarnings;

inline void add_fetch_warning(FetchWarnings& warnings, const char* message) {
  if (!warnings.empty() && warnings.back().message == message) {
    ++warnings.back().count;
    return;
  }
  FetchWarning warning = { message, 1 };
  warnings.push_back(warning);
}

#endif  // DB_FETCHWARNINGS_H
