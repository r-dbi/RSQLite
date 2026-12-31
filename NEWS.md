<!-- NEWS.md is maintained by https://fledge.cynkra.com, contributors should not edit this file -->

# RSQLite (development version)

Changes since v3.54.1: <https://github.com/r-dbi/RSQLite/compare/v3.54.1...main>

## Features

- Errors from SQLite in `dbSendQuery()`, `dbBind()` and `dbFetch()`, in opening the database in `dbConnect()`,
  in `sqliteCopyDatabase()` and in loading extensions are rlang conditions of class `"RSQLite_error"`
  and of a subclass for SQLite's primary result code, such as `"RSQLite_error_constraint"` or `"RSQLite_error_cantopen"`.
  They carry SQLite's result codes in the fields `code`, `extended_code`, `code_name` and `extended_code_name`,
  and name the DBI method or the RSQLite function as their call.
  Their messages are unchanged, see `?"RSQLite-conditions"` (#943).

- `dbSendQueryArrow()`, `dbFetchArrow()`, `dbFetchArrowChunk()`, `dbGetQueryArrow()` and `dbBindArrow()` have RSQLite's own methods,
  which read rows into Arrow arrays and bind Arrow streams directly instead of converting data frames, see `?"SQLiteResultArrow-class"` (#981).
  Integer columns are int32 when every integer of the first chunk of 65536 rows fits into 32 bits, as `dbFetch()` returns R integers then,
  and otherwise follow `bigint` as `dbFetch()` does: int64 by default.
  Unlike DBI's default methods, which converted the data frames of `dbFetch()` and kept such values,
  a later integer beyond 32 bits in an int32 column is `NULL`, and a later real there is truncated, each with a warning.
  Real columns are double, text utf8 and blobs binary,
  and with `extended_types = TRUE` dates, times and timestamps have Arrow's temporal types.
  A value that its column's type changes raises a warning, as in `dbFetch()`.
  `dbFetchArrow()` and `dbGetQueryArrow()` return a lazy stream that reads chunks of 65536 rows as its consumer asks for them,
  also on another thread.
  `dbGetQueryArrow()` hands its result over to the stream, which frees it once it has been read or released.
  The warnings of chunks read on another thread come later on R's main thread,
  for such a stream at the next call on its connection or when R's main thread releases it.
  They are lost if none of these comes: when R drops the connection without another call and the stream is released on another thread,
  or when the stream is released on another thread after `dbDisconnect()`.
  `dbReadTableArrow()` uses these methods through DBI's default.

- `dbCreateTableArrow()`, `dbAppendTableArrow()` and `dbWriteTableArrow()` have RSQLite's own methods,
  which insert the rows of an Arrow stream with one prepared `INSERT` that binds the stream as `dbBindArrow()` does,
  see `?"SQLiteResultArrow-class"` (#982).
  Each runs in a savepoint, so that a stream or an insert that fails part-way leaves the database as it was,
  where DBI's default `dbAppendTableArrow()` kept the chunks before the failure.
  The column types are those that `dbCreateTable()` gives the data frame that nanoarrow converts the schema to,
  except `INTEGER` rather than `REAL` for uint32, int64 and uint64 fields, which keep their values.
  A stream that another result of the connection reads, such as one of `dbReadTableArrow()` on the same table,
  is read to its end before the first row is inserted.
  Fields of types that the Arrow bind can't bind, such as decimals, still go through data frames as before.
  A failed commit, or a failure after which SQLite rolled the transaction back, leaves no transaction open and raises its own error.
  The methods refuse arguments that they don't use, such as `field.types`, which DBI's default methods ignored.

- `dbSendQueryArrow()`, `dbGetQueryArrow()`, `dbReadTableArrow()`, `dbFetchArrow()` and `dbFetchArrowChunk()` have a `schema` argument
  that requests the Arrow types of the columns, such as int8, uint64, bool, float, large_utf8, date64, or timestamps in any unit and time zone,
  see the "Requested types" section of `?"SQLiteResultArrow-class"` (#984).
  Fields with names request the types of the columns of these names and leave the other columns to the first chunk,
  and fields without names request the types of all columns by position.
  A requested type replaces int32 for integers that fit and `bigint`.
  A schema that the result can't take fails before any row is read, with an error of class `"RSQLite_error_schema"`.
  `dbReadTableArrow()` has RSQLite's own method, and these methods refuse arguments that they don't use, which they ignored before.

## Bug fixes

- `dbWriteTable()` and `dbAppendTable()` no longer advance R's random number generator:
  their savepoints are numbered rather than named at random (#982).

- A condition that leaves the busy handler of `sqliteSetBusyHandler()` by a jump,
  such as a `message()` caught by a `tryCatch()` further out,
  reaches R once SQLite's call has returned, instead of jumping through SQLite's C code.
  A handler value that isn't a single number or logical fails the call with an error that says so (#941, #978).
  `dbWriteTable()` from a file that fails outside a transaction rolls back with `ROLLBACK`,
  which releases its locks also while another connection holds one.

- `dbBind()` binds parameters whose names are all empty by position for anonymous (`?`) and numbered (`?NNN`) placeholders,
  as unnamed parameters, instead of refusing them as named (#927).

- For read-only queries, `dbGetQuery(n = k)` and `dbFetch(n = k)` return k rows without an error
  where they failed before because the step past the k-th row failed.
  After `dbFetch()`, `dbHasCompleted()` stays `FALSE` until the next fetch raises that error.
  Statements that write still fail at once (#933).

- `dbClearResult()` called from a calling handler of a warning that `dbFetch()` raises before it reads, or from a busy handler,
  fails for the result whose fetch or bind is running, instead of freeing its statement under the running code and crashing R.
  A fetch, a bind or `dbColumnInfo()` of that result from such a handler fails too, and so does a new query on its connection (#934).

- The warning raised when `dbGetQuery()`, `dbSendQuery()` or `dbFetch()` runs a statement that is not a query
  no longer names the internal call `result_fetch()`: its `conditionCall()` is `NULL` (#934).

- `dbFetch()` never restarts a statement after an error.
  An error that leaves a fetch completes the result and ends its statement, which releases its read lock:
  an error from SQLite, a parameter set that fails to bind, an error while converting values, or an interrupt.
  `dbHasCompleted()` then returns `TRUE`, and further fetches return zero rows until the next `dbBind()`.
  Before, the next fetch returned a row of `NA` and ran the statement again from its first row.
  It ran a parameter set that had failed to bind with `NULL`, and a write that had failed, also in `dbBind()`, once more.
  `dbGetRowCount()` counts the rows of a fetch only once they are returned (#935).
  The warnings about the values, such as mixed types or a date that can't be parsed, come once the fetch has read its rows.
  A warning made an error with `options(warn = 2)`, or caught by `tryCatch(warning = )`, loses the rows of that fetch only:
  they count in `dbGetRowCount()`, and the next fetch goes on after them.
  Before, the next fetch converted the row of a date, time or timestamp that couldn't be parsed again (#977).

- After a `dbBind()` whose parameters fail to bind or to run, also in the first row,
  `dbHasCompleted()` returns `FALSE`
  and `dbGetRowsAffected()` counts the rows changed since that bind.
  `dbFetch()` then asks for a new bind with "Query needs to be bound before fetching".
  Input that `dbBind()` refuses before binding keeps the previous binding:
  the wrong number of parameters, or a vector it can't bind, such as a complex one or a list with an element that is neither raw nor `NULL`.
  RSQLite 3.54.1 returned `TRUE` and `NA` when the first row failed to bind (#936).
  A list element that `dbBind()` can't bind no longer runs the parameter sets before it.
  In `dbGetQuery()`, the error of such an element in a later row now has the call `dbBind()` and carries no `rows`.
  A zero-length vector that `dbBind()` can't bind, such as `raw(0)` or `complex(0)`, is refused too instead of binding zero rows (#976).

- `sqliteIsTransacting()`, and `sqliteCopyDatabase()` from a disconnected connection,
  fail with "Invalid or closed connection" instead of crashing R (#939, #942).
  A connection that was saved and restored fails the same way instead of with "bad_weak_ptr".
  `initExtension()`, and `sqliteCopyDatabase()` to a disconnected connection, fail the same way instead of with "disconnected".
  `sqliteCopyDatabase()` with the same connection as source and destination fails with SQLite's error instead of crashing R.
  A copy that fails releases its locks on the destination.

- An SQLite error in `dbFetch()` or `dbGetQuery()` carries the rows that the fetch read before the error,
  as a data frame in the field `rows` of the condition, instead of losing them (#872, #945).
  The rows have the types and row names that the fetch would have returned, and count in `dbGetRowCount()`;
  row names that can't be set leave the rows as they were read.
  The message of the error adds a line that points to the rows,
  and building the rows raises no warnings that could replace the error.
  The error of the step past the rows of the previous fetch carries zero rows.
  Errors while converting values and interrupts carry no rows.

- `dbExecute()` runs every parameter set of a statement that writes and returns rows,
  such as `INSERT ... RETURNING` or `UPDATE ... RETURNING`, and raises an error from any of them.
  Before, it ran only the first parameter set.
  `dbExecute()` and `dbGetRowsAffected()` count the changed rows also for such a statement, where they returned 0 (#946, #948).
  `dbSendStatement()` and `dbBind()` run it to the end and drop its rows,
  also for a `PRAGMA` that writes and returns a row, such as `PRAGMA journal_mode = WAL`.
  `dbFetch()` then returns zero rows, the first time after each bind with a warning that the rows were discarded.
  `dbGetQuery()` and `dbSendQuery()` still return the rows, as `dbSendStatement()` does for a read-only statement or `EXPLAIN`.
  An interrupt stops a long run of parameter sets of any statement, like an error in one of them.
  An SQLite error of such a statement in `dbExecute()` names `dbSendStatement()` as its call, or `dbBind()` when `params` are given.
  RSQLite 3.54.1 gave no call.

- `dbDisconnect()` unregisters a busy handler set by `sqliteSetBusyHandler()` with a function,
  so that a step of a result left open on the connection fails with an error without calling the released handler,
  which could crash R (#966).
  A busy timeout set with an integer still applies.

- `dbColumnInfo()` and `dbFetch(n = 0)` decide the column types of the next row without converting its values.
  They no longer warn about values of mixed types or about values that `extended_types = TRUE` can't convert,
  and no longer fail when SQLite runs out of memory for a large text value; the types they return are unchanged.
  The fetch that returns the row warns about it,
  also about a blob in a character column, which their conversion turned into text before (#951).


# RSQLite 3.54.1 (2026-11-28)

## Breaking changes

- Deprecate setting the `row.names` default via pkgconfig, and move pkgconfig to Suggests (#805). The `row.names` arguments now default to `FALSE`; a default set with `pkgconfig::set_config()` is honored with a warning only if pkgconfig is already loaded. Pass `row.names` explicitly instead.

## Features

- Upgrade bundled SQLite to 3.54.1 (#827, #901).

- Check text read into a character column for valid UTF-8 with the new opt-in `dbConnect(check_utf8 = TRUE)` (#845, #846).

## Bug fixes

- Fix various protection and memory issues (#889, #890, #894, #826, #884, #879, #883, #868, #869).

- Count rows in 64 bits, so that `dbGetRowCount()` and `dbGetRowsAffected()` report correct counts (as `numeric`) for very large results (#858).

- Build from source on Windows with Rtools 4.2, by keeping the last occurrence of each library when deduplicating the libcurl flags (#903, #905).

- Stop printing the response headers of every remote open over the HTTP VFS (#839).

- Load the default extensions on HTTP VFS connections, including those opened by `sqliteRemote()` (#840, #841).


# RSQLite 3.53.3 (2026-06-28)

## Features

- Upgrade bundled SQLite to 3.53.3 (#761).

## Bug fixes

- Restore C90 and C17 compatibility of the bundled HTTP VFS sources (`http.c`), fixing builds with stricter system compilers (@davidrsch, #750).


# RSQLite 3.53.2 (2026-06-14)


## Features

- Upgrade bundled SQLite to 3.53.2 (#729).

- Optional HTTP/HTTPS VFS for read-only remote databases (@davidrsch, #680).

## Chore

- Remove vendored object files from the source tarball via cleanup scripts (#736).

- Rename `deps.mk` to `Makevars.deps` for `R CMD check` compatibility (#734).


# RSQLite 3.53.1 (2026-05-22)

## Features

- Upgrade bundled SQLite to 3.53.1 (#711).


# RSQLite 3.52.0 (2026-05-09)

## Features

- Upgrade bundled SQLite to 3.52.0 (#696), the package version is now aligned with the SQLite version.

- Implement `dbListObjects()` for attached SQLite databases with schema prefix support (#689, #690).

- Enable the percentile extension.


# RSQLite 2.4.6 (2026-02-05)

## Features

- Upgrade bundled SQLite to 3.51.2, upgrade extensions (#673).

## Chore

- Remove plogr (#683).

- Format C++ code with clang-format.

# RSQLite 2.4.5 (2025-11-30)

## Features

- Upgrade bundled SQLite to 3.51.1 (#661).

# RSQLite 2.4.4 (2025-11-05)

## Features

- Upgrade bundled SQLite to 3.51.0 (#648).

## Continuous integration

- Loosen timeout on macOS.

- Avoid accessing Fossil for upgrade.

# RSQLite 2.4.3 (2025-08-01)

## Features

- Upgrade bundled SQLite to 3.50.4 (#616).

# RSQLite 2.4.2 (2025-07-18)

## Features

- Upgrade bundled SQLite to 3.50.3 (#613).

## Documentation

- Mentioned version of bundled SQLite in `DESCRIPTION`.

# RSQLite 2.4.1 (2025-06-08)

## Features

- Upgrade bundled SQLite to 3.50.1 (#606).

# RSQLite 2.4.0 (2025-05-31)

## Features

- Upgrade bundled SQLite to 3.50.0 (#602).

- Rebuild in case of configuration changes (#597).

# RSQLite 2.3.11 (2025-05-04)

## Bug fixes

- Compilation with `gcc` works again (#592, #594).

# RSQLite 2.3.10 (2025-05-02)

## Bug fixes

- Avoid unnecessary `-I` switches (#512, #587).

## Features

- Upgrade bundled SQLite to 3.49.1 (#571).

## Chore

- Track dependencies between sources and headers (#586).

## Testing

- Bump DBItest version.

# RSQLite 2.3.9 (2024-12-03)

## Features

- Upgrade bundled SQLite to 3.47.1 (#550).

## Bug fixes

- Avoid memory leak (#553).

- Fix valgrind error (#552).

# RSQLite 2.3.8 (2024-11-17)

## Bug fixes

- Ensure that `testthat::skip()` is only called in RSQLite's own tests, never in the tests for other packages (@jeanetteclark, #515, #516).

## Features

- Upgrade bundled SQLite to 3.47.0 (#525).

- Add uuid extension (@rfhb, #517).

## Documentation

- Reword warning message for misuse of `dbGetQuery()`/`dbSendQuery()`/`dbFetch()` (#524, @mikmart).

# RSQLite 2.3.7 (2024-05-26)

## Breaking changes

- Breaking change: Avoid appending a numeric suffix to duplicate column names (#503).

## Features

- Upgrade bundled SQLite to 3.46.0 (#510).
- Add `Id` method to `dbExistsTable()` (@kjellpk, #498, #499).
- Breaking change: Avoid appending a numeric suffix to duplicate column names (#503).

## Documentation

- Set BS version explicitly for now (@maelle, #506).

## Testing

- Fix test on FreeBSD (@nunotexbsd, #502, #504).

# RSQLite 2.3.6 (2024-03-31)

## Features

- Upgrade bundled SQLite to 3.45.2 (#500).

## Documentation

- Use dbitemplate (@maelle, #496).

# RSQLite 2.3.5 (2024-01-20)

## Features

- Upgrade bundled SQLite to 3.45.0 (#491).

## Chore

- Update to upcoming DBItest 1.8.1 (#488, #492).

- Remove compiler warning about unused variable (#486).

# RSQLite 2.3.4 (2023-12-07)

## Bug fixes

- Fix compiler warning regarding formatting specifier used in `Rf_warning()` (#482).

- Upgrade bundled SQLite to 3.44.2 (#479).

## Chore

- Use `check_suggested()` standalone for hms package (#477).

# RSQLite 2.3.3 (2023-11-04)

## Features

- Upgrade bundled SQLite to 3.43.2 (#473).

- New `sqliteIsTransacting()` that returns if a transaction is active on the current connection (@bpvgoncalves, #462, #464).

## Testing

- Skip DBItest tests if not installed.

# RSQLite 2.3.2 (2023-10-27)

## Features

- Upgrade bundled SQLite to 3.42.0 (#461).

## Internal

- Require cpp11 \>= 0.4.0 (#456).

# RSQLite 2.3.1 (2023-04-03)

## Features

- Upgrade bundled SQLite to 3.41.2 (#455).

## Chore

- Require cpp11 \>= 0.4.0 in `DESCRIPTION` (#456).

# RSQLite 2.3.0 (2023-02-13)

## Features

- Upgrade bundled SQLite to 3.40.1 (#448).

## Chore

- Upgrade boost to 1.81.0-1 (#450).

- Clean up GitPod configuration.

- Replace Rcpp by cpp11 (@Antonov548, #441).

# RSQLite 2.2.20 (2022-12-21)

## Features

- Upgrade bundled SQLite to 3.40.0 (#446).

## Tests

- Fix test on non-UTF-8 locales.

## Internal

- GitPod and cmake integration.

# RSQLite 2.2.19 (2022-11-22)

## Bug fixes

- Add missing boost headers for icpc compiler (@lolow, #442, #443).

## Internal

- Use testthat edition 3 (#438).

# RSQLite 2.2.18 (2022-10-04)

- Upgrade bundled SQLite to 3.39.4 (#435).

# RSQLite 2.2.17 (2022-09-09)

- Upgrade bundled SQLite to 3.39.3 (#433).

# RSQLite 2.2.16 (2022-08-16)

- Upgrade bundled SQLite to 3.39.2 (#431).

# RSQLite 2.2.15 (2022-07-15)

- Upgrade bundled SQLite to 3.39.1 (#429).

# RSQLite 2.2.14 (2022-05-05)

- Upgrade bundled SQLite to version 3.38.5 (#421, #423).

# RSQLite 2.2.13 (2022-04-29)

- Upgrade bundled SQLite to version 3.38.3 (#418).

# RSQLite 2.2.12 (2022-04-02)

## Features

- Upgrade bundled SQLite to version 3.38.2 (#415).

## Internal

- Prefer `empty()` over `size() == 0` (#410, @MichaelChirico).

- Refactor to improve code consistency (#411, @MichaelChirico).

- Use more parsimonious header to avoid CRAN warnings.

# RSQLite 2.2.11 (2022-03-07)

## Features

- `initExtension()` gains `extension` argument (#407, #408) with options
  `"math"`, `"regexp"`, `"series"` and `"csv"` (#274, #389, @mgirlich).

- Upgrade bundled SQLite to version 3.38.0 (#405).

## Bug fixes

- Skip failing test on CRAN.

# RSQLite 2.2.10 (2022-02-16)

## Features

- Upgrade bundled SQLite to version 3.37.2 (#403).

## Documentation

- Explain reason for bundling SQLite sources.
- Add known SQLite authors to `DESCRIPTION`.

## Internal

- Add test for interrupt behavior in `sqliteSetBusyHandler()` (#401).
- Make method definition more similar to S3. All `setMethod()` calls refer to top-level functions (#396).

# RSQLite 2.2.9 (2021-12-06)

## Features

- Upgrade bundled SQLite to version 3.37.0 (#392).
- `dbConnect()` now supports URIs that start with `file://` for the `dbname` argument. The SQLite code is now built with the `SQLITE_USE_URI` (#390, @tschoonj).

## Bug fixes

- `dbBegin()`, `dbCommit()` and `dbRollback()` support keywords in savepoint names (#386).

## Internal

- Adapt to DBItest 1.7.2 (#385).
- Enable all DBItest tests, passing now.

# RSQLite 2.2.8 (2021-08-21)

- Upgrade bundled SQLite to version 3.36.0 (#374).
- Fix build on CentOS 7 (#367).
- Busy callback emits message instead of warning (#355).
- Avoid using memoise at build time (#371).

# RSQLite 2.2.7 (2021-04-22)

- Remove RStudio Connection pane support due to problems reported by users (#352).
- Upgrade bundled SQLite to version 3.35.5 (#368).

# RSQLite 2.2.6 (2021-04-11)

- Upgrade bundled SQLite to 3.35.4 (#361).
- Implement RStudio Connection Contract (#352, @edwindj).
- `dbDataType()` supports extended types for connections created with `extended_types = TRUE` (#360, @ablack3).
- `dbWriteTable()` creates tables with extended types for connections created with `extended_types = TRUE` (#360, @ablack3).
- Remove BH dependency by inlining the header files (#362).

# RSQLite 2.2.5 (2021-03-25)

- Upgrade bundled SQLite to version 3.35.2 (#357).
- If the busy handler fails, the transaction is aborted explicitly (#348, @gaborcsardi).

# RSQLite 2.2.4 (2021-03-12)

## Features

- Improve concurrency behavior with multiple writers (#280, @gaborcsardi).
- New `sqliteSetBusyHandler()` helps configure what SQLite should do when the database is locked (#280, @gaborcsardi).
- `dbConnect()` gains an `extended_types` argument that adds support for date, time and timestamp columns. If a column has a declared type `DATE`, `TIME` or `TIMESTAMP`, it is returned as `Date`, `hms` or `POSIXct` value, respectively (#333, @anderic1).
- Upgrade bundled SQLite to version 3.34.1 (#342).

# RSQLite 2.2.3 (2021-01-24)

## Features

- Upgrade bundled SQLite to version 3.34.1 (#342).
- `dbConnect()` gains an `extended_types` argument that adds support for date, time and timestamp columns. If a column has a declared type `DATE`, `TIME` or `TIMESTAMP`, it is returned as `Date`, `hms` or `POSIXct` value, respectively (#333, @anderic1).

# RSQLite 2.2.2 (2021-01-04)

## Features

- Upgrade bundled SQLite to version 3.34 (#337).

## Bug fixes

- `dbWriteTable()` and `dbAppendTable()` use transactions with unique savepoint IDs (#338).
- Loading extensions works when RSQLite is installed in a path with non-ASCII characters (#310).

## Internal

- Implement automatic upgrade of bundled SQLite via GitHub Actions (#335).
- Switch to GitHub Actions (#331).

# RSQLite 2.2.1 (2020-09-28)

- Upgrade to SQLite 3.33.0 (#321).
- Use transaction for faster processing in `dbAppendTable()` (#306).
- Strings and blobs now can have a size of up to 2 GB (#314, @shutinet).
- Multipart queries now give a warning (#313).

# RSQLite 2.2.0 (2020-01-07)

- Avoid mangling column names (#259).

# RSQLite 2.1.5 (2019-12-18)

- Upgrade bundled sqlite version to 3.30.1.
- Implement `dbGetInfo()` for driver and connection objects (#117).
- Remove custom `dbListFields()` method (#228).
- Only export relevant symbols to the shared library (#303, @troels).
- Fulfill requirements for CII badge (#300, @TSchiefer).

# RSQLite 2.1.4 (2019-12-04)

- Replace `std::mem_fn()` by `boost::mem_fn()` which works for older compilers.

# RSQLite 2.1.3 (2019-12-03)

- Replace `std::mem_fun_ref()` by `std::mem_fn()`.

# RSQLite 2.1.2 (2019-07-24)

## Bundled library

- Upgrade bundled sqlite version to 3.29.0.

## Compatibility fixes

- Compatibility with new releases of blob and hms.

- `dbUnquoteIdentifier()` also handles unquoted identifiers of the form `table` or `schema.table`, for compatibility with dbplyr.

## Bug fixes

- Fix query for listing tables in schema (#279).

- Coercing `NULL` values to `integer64` and `numeric` now works in corner cases (#291).

- `dbExistsTable()` works in corner cases where the table name contains backticks (#275).

- Error messages are encoded in UTF-8.

- Column names are marked as UTF-8 on return, to fix encoding problems on Windows (#276, @shrektan).

- Fix segmentation fault when an open connection is garbage-collected with `options(warn = 2)` (#245).

## New features

- Add regular expression operator (#296, @rfhb).

## Internal

- Load extensions through API call, to support repeated loading.

- Align `DbResult` and other classes with RPostgres and RMariaDB.

- Tested with R >= 3.2 only (but not declared).

- Use `default_skip`.

- Improve warning when `dbGetQuery()` is called with a statement (#226).

- Add test for correct use of non-UTF8-encoded column names (#277, @wush978).

- Avoid including the call in errors.

# RSQLite 2.1.1 (2018-05-05)

- Breaking change: The `field.types` argument to `dbWriteTable()` no longer takes precedence when defining the order of the columns in the new table.
- Add support for `bigint` argument to `dbConnect()`, supported values are `"integer64"`, `"integer"`, `"numeric"` and `"character"`. Large integers are returned as values of that type (r-dbi/DBItest#133).
- Data frames resulting from a query always have unique non-empty column names (r-dbi/DBItest#137).
- New arguments `temporary` and `fail_if_missing` (default: `TRUE`) to `dbRemoveTable()` (r-dbi/DBI#141, r-dbi/DBI#197).
- Using `dbCreateTable()` and `dbAppendTable()` internally (r-dbi/DBI#74).
- Implement `format()` method for `SqliteConnection` (r-dbi/DBI#163).
- Reexporting `Id()`, `DBI::dbIsReadOnly()` and `DBI::dbCanConnect()`.
- Now imports DBI 1.0.0.

# RSQLite 2.1.0 (2018-03-29)

## Bug fixes

- Fix rchk warnings on CRAN (#250).
- `dbRowsAffected()` and `dbExecute()` return zero after a `DROP TABLE` statement, and not the number of rows affected by the last `INSERT`, `UPDATE`, or `DELETE` (#238).
- `dbIsValid()` returns `FALSE` instead of throwing an error for an invalid connection object (#217).
- Names in the `x` argument to `dbQuoteIdentifier()` are preserved in the output (r-lib/DBI#173).
- Ignore invalid UTF-8 strings in `dbQuoteIdentifier()` (r-dbi/DBItest#156).

## Features

- Update bundled sqlite3 library to 3.22 (#252).
- Values of class `"integer64"` are now supported for `dbWriteTable()` and `dbBind()` (#243).
- New connections now automatically load default RSQLite extensions (#236).
- Implement `dbUnquoteIdentifier()`.

## Internal

- Now raising error if `dbBind()` is called with too many named arguments, according to spec.
- Refactor connection and result handling to be more similar to other backends.

# RSQLite 2.0 (2017-06-18)

## API changes

- Updated embedded SQLite to 3.19.3.
- 64-bit integers are returned as `integer64` vectors. The `bit64` package is imported to support this data type (#65).
- The `row.names` argument to `dbFetch()`, `dbReadTable()`, `dbWriteTable()`, `sqliteBuildTableDefinition()`, and `sqlData()` now defaults to `FALSE`. (This also affects `dbGetQuery()`.) The old default can be restored temporarily on a per-package basis by calling `pkgconfig::set_config("RSQLite::row.names.query" = NA)`. `NULL` is a valid value for the `row.names` argument, same as `FALSE` (#210).
- The `name` argument to `dbBegin()`, `dbCommit()`, and `dbRollback()` is now declared after the ellipsis. Code that calls these methods with an unnamed second argument still works but receives a warning (#208).
- The `select.cols` argument to `dbReadTable()` is deprecated, use `dbGetQuery()` with a `SELECT` query instead (#185).
- The methods related to tables (`dbReadTable()`, `dbWriteTable()`, `dbExistsTable()`, and `dbRemoveTable()`) always treat the `name` argument as literal name, even if it contains backticks. This breaks the CRAN version (but not the GitHub version) of the sqldf package (#188).
- `dbWriteTable(append = TRUE)` raises an error if column names are not the same in the data and the existing table (#165).
- `dbFetch()` now errs for `n < -1`, and accepts `n == Inf`.
- Removed dummy `dbGetQuery()` method introduced for compatibility with some Bioconductor packages (#187).
- `sqlData()` now returns quoted strings, like the default implementation in DBI (#207).
- `dbWriteTable()` returns invisibly.
- Now returning objects of type `blob` for blobs (#189).
- `dbGetRowsAffected()` now returns `NA` for a statement with placeholders, if `dbBind()` has not been called.
- If a column contains incompatible values (e.g., numbers and strings), a warning is raised in `dbFetch()` (#161).
- Failing to set `PRAGMA cache_size` or `PRAGMA synchronous` in `dbConnect()` now gives a clear warning (#197).
- Improve warning message if named parameters are not used in `dbGetPreparedQuery()` or `dbSendPreparedQuery()` (#193).
- SQLite collects additional histogram data during `ANALYZE`, which may lead to faster executions of queries (#124).

## Bug fixes

- Identifiers are now escaped with backticks, to avoid ambiguous handling of double quotes in the context of strings (#123).
- Fix `dbBind()` behavior and tests. Attempting to bind to a query without parameters throws an error (#114).
- Fix corner case when repeatedly fetching from columns that don't have an affinity.
- The `variance()` and `stdev()` extension functions now return `NULL` for input of length 1 (#201).
- Fix roundtrip of `raw` columns (#116).

## Documentation

- Remove redundant documentation, link to `DBI` more prominently (#186).

## Internal

- Most DBItest tests now pass. Reduced number of skips shown for tests.
- C++ code now compiles with strict compiler settings `-Wall -Wextra -pedantic -Wconversion`.
- Restore compatibility with older compilers/libraries by using <boost/limits.hpp> (#206).
- Use `boost/cstdint` instead of compound data type for 64-bit values (#198).
- Remove `Makevars.local` logic, resolve installation issues with non-GNU Make (#203).
- All methods of DBI are reexported.
- Registering native functions, as required by R >= 3.4.0.
- Use UTF-8 encoded file names as required by the SQLite API, to support non-ASCII file names (#211).
- Calling `dbFetch(n = 0)` instead of `dbFetch(n = 1)` in `dbListFields()`.
- Exclude SQLite3 source code from coverage computation again (#204).

# RSQLite 1.1-2 (2017-01-07)

- Check reverse dependencies.
- Check and warn if the `name` argument is quoted in `dbReadTable()` and `dbRemoveTable()`, for compatibility with `sqldf` (#196).

# RSQLite 1.1-1 (2016-12-10)

- Fix protection issue that could lead to memory access errors when fetching `BLOB` data (#192, #194, @MikeBadescu).

# RSQLite 1.1 (2016-11-25)

- New maintainer: Kirill Müller.

## Bundled SQLite

- RSQLite always builds with the included source, which is located in `src/sqlite3`. This prevents bugs due to API mismatches and considerably simplifies the build process.

- Current version: 3.11.1.

- Enable JSON1 extension (#152, @tigertoes).

- Include support for FTS5 (@mkuhn).

- Compilation limits `SQLITE_MAX_VARIABLE_NUMBER` and `SQLITE_MAX_COLUMN` have been reset to the defaults. The documentation suggests setting to such high values is a bad idea.

- Header files for `sqlite3` are no longer installed, linking to the package is not possible anymore. Packages that require access to the low-level sqlite3 API should bundle their own copy.

## Breaking changes

- `RSQLite()` no longer automatically attaches DBI when loaded. This is to
  encourage you to use `library(DBI); dbConnect(RSQLite::SQLite())`.

- Functions that take a table name, such as `dbWriteTable()` and `dbReadTable()`,
  now quote the table name via `dbQuoteIdentifier()`.
  This means that caller-quoted names should be marked as such with `DBI::SQL()`.

## New features

- RSQLite has been rewritten (essentially from scratch) in C++ with
  Rcpp. This has considerably reduced the amount of code, and allows us to
  take advantage of the more sophisticated memory management tools available in
  Rcpp. This rewrite should yield some minor performance improvements, but
  most importantly protect against memory leaks and crashes. It also provides
  a better base for future development. In particular, it is now technically
  possible to have multiple result sets per connection, although this feature
  is currently disabled (#150).

- You can now use SQLite's URL specification for databases. This allows you to
  create [shared in-memory](https://www.sqlite.org/inmemorydb.html) databases
  (#70).

- Queries (#69), query parameters and table data are always converted to UTF-8 before being sent to the database.

- Adapted to `DBI` 0.5, new code should use `dbExecute()` instead of `dbGetQuery()`, and `dbSendStatement()` instead of `dbSendQuery()` where appropriate.

- New strategy for prepared queries. Create a prepared query with `dbSendQuery()` or `dbSendStatement()` and bind values with `dbBind()`. The same query/statement can be executed efficiently multiple times by passing a data-frame-like object (#168, #178, #181).

- `dbSendQuery()`, `dbGetQuery()`, `dbSendStatement()` and `dbExecute()`
  also support inline parameterised queries,
  like `dbGetQuery(datasetsDb(), "SELECT * FROM mtcars WHERE cyl = :cyl",
params = list(cyl = 4))`. This has no performance benefits but protects you
  from SQL injection attacks.

- Improve column type inference: the first non-`NULL` value decides the type of a column (#111). If there are no non-`NULL` values, the column affinity is used, determined according to sqlite3 rules (#160).

- `dbFetch()` uses the same row name strategy as `dbReadTable()` (#53).

- `dbColumnInfo()` will now return information even before you've retrieved any data.

- New `sqliteVersion()` prints the header and library versions of RSQLite.

- Deprecation warnings are given only once, with a clear reference to the source.

- `datasetsDb()` now returns a read-only database, to avoid modifications to the installed file.

## Deprecated functions

- `make.db.names()` has been formally deprecated. Please use `dbQuoteIdentifier()` instead. This function is also used in `dbReadTable()`, `dbRemoveTable()`, and `dbListFields()` (#106, #132).

- `sqliteBuildTableDefinition()` has been deprecated. Use `DBI::sqlCreateTable()` instead.

- `dbGetException()` now raises a deprecation warning and always returns `list(errorNum = 0L, errorMsg = "OK")`, because querying the last SQLite error only works if an error actually occurred (#129).

- `dbSendPreparedQuery()` and `dbGetPreparedQuery()` have been reimplemented (with deprecation warning) using `dbSendQuery()`, `dbBind()` and `dbFetch()` for compatibility with existing packages (#100, #153, #168, #181). Please convert to the new API, because the old function may be removed completely very soon: They were never part of the official API, and do less argument checking than the new APIs. Both `dbSendPreparedQuery()` and `dbGetPreparedQuery()` ignore parameters not found in the query, with a warning (#174).

- Reimplemented `dbListResults()` (with deprecation warning) for compatibility with existing packages (#154).

- Soft-deprecated `dbGetInfo()`: The "Result" method is implemented by DBI, the methods for the other classes raise a warning (#137). It's now better to access the metadata with individual functions `dbHasCompleted()`, `dbGetRowCount()` and `dbGetRowsAffected()`.

- All `summary()` methods have been removed: the same information is now displayed in the `show()` methods, which were previously pretty useless.

## Compatibility fixes

- The `raw` data type is supported in `dbWriteTable()`, creates a `TEXT` column with a warning (#173).

- Numeric values for the `row.names` argument are converted to logical, with a warning (#170).

- If the number of data frame columns matches the number of existing columns for `dbWriteTable(append = TRUE)`, columns will be matched by position for compatibility, with a warning in case of a name mismatch (#164).

- `dbWriteTable()` supports the `field.types` argument when creating a new table (#171), and the `temporary` argument, default `FALSE` (#113).

- Reexporting `dbGetQuery()` and `dbDriver()` (#147, #148, #183).

- `sqliteCopyDatabase()` accepts character as `to` argument again, in this case a temporary connection is opened.

- Reimplemented `dbWriteTable("SQLiteConnection", "character", "character")` for import of CSV files, using a function from the old codebase (#151).

- `dbWriteTable("SQLiteConnection", "character", "data.frame")` looks
  for table names already enclosed in backticks and uses these,
  (with a warning), for compatibility with the sqldf package.

## Performance

- The `dbExistsTable()` function now works faster by filtering the list of tables using SQL (#166).

## Documentation

- Start on a basic vignette: `vignette("RSQLite")` (#50).

- Reworked function and method documentation, removed old documentation (#121).

- Using `dbExecute()` in documentation and examples.

- Using both `":memory:"` and `":file::memory:"` in documentation.

- Added additional documentation and unit tests for
  [autoincrement keys](https://www.sqlite.org/autoinc.html) (#119, @wibeasley).

## Internal

- Avoid warning about missing `long long` data type in C++98 by using a compound data type built from two 32-bit integers, with static assert that the size is 8 indeed.

- Remove all compilation warnings.

- All DBI methods contain an ellipsis `...` in their signature. Only the `name` argument to the transaction methods appears before the ellipsis for compatibility reasons.

- Using the `DBItest` package for testing (#105), with the new `constructor_relax_args` tweak.

- Using the `plogr` for logging at the C++ level, can be enabled via `RSQLite:::init_logging()`.

- Using new `sqlRownamesToColumn()` and `sqlColumnToRownames()` (rstats-db/DBI#91).

- Using `astyle` for code formatting (#159), also in tests (but only if sources can be located), stripped space at end of line in all source files.

- Tracking dependencies between source and header files (#138).

- Moved all functions from headers to modules (#162).

- Fixed all warnings in tests (#157).

- Checking message wording for deprecation warnings (#157).

- Testing simple and named transactions (#163).

- Using container-based builds and development version of `testthat` on Travis.

- Enabled AppVeyor testing.

- Differential reverse dependency checks.

- Added upgrade script for sqlite3 sources and creation script for the datasets database to the `data-raw` directory.

# RSQLite 1.0.0 (2014-10-25)

## New features

- Updated to SQLite 3.8.6

- Added `datasetsDb()`, a bundled SQLite database containing all data frames
  in the datasets package (#15).

- Inlined `RSQLite.extfuns` - use `initExtension()` to load the many
  useful extension functions (#44).

- Methods no longer automatically clone the connection if there is an open
  result set. This was implement inconsistently in a handful of places (#22).
  RSQLite is now more forgiving if you forget to close a result set - it will
  close it for you, with a warning. It's still good practice to clean up
  after yourself, but you don't have to.

- `dbBegin()`, `dbCommit()`, `dbRollback()` throw errors on failure, rather than
  return `FALSE`. They all gain a `name` argument to specify named savepoints.

- `dbFetch()` method added (`fetch()` will be deprecated in the future)

- `dbRemoveTable()` throws errors on failure, rather than returning `FALSE`.

- `dbWriteTable()` has been rewritten:
  - It quotes field names using `dbQuoteIdentifier()`, rather
    than use a flawed black-list based approach with name munging.

  - It now throws errors on failure, rather than returning FALSE.

  - It will automatically add row names only if they are character, not integer.

  - When loading a file from disk, `dbWriteTable()` will no longer
    attempt to guess the correct values for `row.names` and `header` - instead
    supply them explicitly if the defaults are incorrect.

  - It uses named save points so it can be nested inside other
    transactions (#41).

  - When given a zero-row data frame it will just creates the table
    definition (#35).

## Changes to objects

- The `dbname`, `loadable.extensions`, `flags` and `vfs` properties of
  a SqliteConnection are now slots. Access them directly instead of using
  `dbGetInfo()`.

## Deprecated and removed functions

- RSQLite is no longer nominally compatible with S (#39).

- `idIsValid()` is deprecated. Please use `dbIsValid()` instead.

- `dbBeginTransaction()` has been deprecated. Please use `dbBegin()` instead.

- `dbCallProc()` method removed, since generic is now deprecated.

- Renamed `dbBuildTableDefinition()` to `sqliteBuildTableDefinition()`
  to avoid implying it's a DBI generic. Old function is aliased to new with
  a warning.

- `dbFetch()` no longer numbers row names sequentially between fetches.

- `safe.write()` is no longer exported as it shouldn't be part of the
  public RSQLite interface (#26).

- Internal `sqlite*()` functions are no longer exported (#20).

- Removed `SqliteObject` and `dbObject` classes, modifying `SqliteDriver`,
  `SqliteConnection`, and `SqliteResult` to use composition instead of multiple
  inheritance.

# Version 0.11.6

- Upgrade to SQLite 3.8.4.2

# Version 0.11.5

- Include temporary tables in dbListTables()

- Added Rstudio project file

- Added select.cols capability to sqliteReadTable()

# Version 0.11.4

- Upgrade to SQLite 3.7.7

- Fix bug in dbWriteTable preventing use of colClasses argument from
  being used to control input types.

# Version 0.11.3

- Upgrade to SQLite 3.7.16.2

# Version 0.11.2

- Upgrade to SQLite 3.7.14

# Version 0.11.1

- Prevent RSQLite from crashing R when operations are attempted on
  expired (closed) connections.

# Version 0.11.0

- Enhance type detection in sqliteDataType (dbDataType). The storage
  mode of a data.frame column is now used as part of the type
  detection. Prior to this patch, all vectors with class other than
  numeric or logical were mapped to a TEXT column. This patch uses the
  output of storage.mode to map to integer and double vectors to
  INTEGER and REAL columns, respectively. All other modes are mapped
  to a TEXT column.

- Detection of BLOBs was narrowed slightly. The code now treats only
  objects with data.class(obj) == "list" as BLOBs. Previously, is.list
  was used which could return TRUE for lists of various classes.

- Fix bug in sqliteImportFile (used by dbWriteTable) that prevented a
  comment character from being specified for the input file.

- Increase compile-time SQLite limits for maximum number of columns in
  a table to 30000 and maximum number of parameters (?N) in a SELECT
  to 40000. Use of wide tables is not encouraged. The default values
  for SQLite are 2000 and 999, respectively. Databases containing
  tables with more than 2000 columns may not be compatible with
  versions of SQLite compiled with default settings.

- Upgrade to SQLite 3.7.9.

# Version 0.10.0

- Upgrade to SQLite 3.7.8.

# Version 0.9-5

- Fix error handling for prepared queries when bind data is missing a
  named parameter.

# Version 0.9-4

- Fix incorrect handling of NA's for character data in the code that
  binds parameters to a SQL query. The string "NA" was incorrectly
  interpreted as a missing value.

# Version 0.9-3

- Upgrade SQLite to 3.7.3. See https://www.sqlite.org/changes.html
  for release notes for SQLite.

- Enable the sounder(X) function via the SQLITE_SOUNDEX compile time
  flag. See https://www.sqlite.org/lang_corefunc.html#soundex for
  details.

# Version 0.9-2

- Fix two missing PROTECTs in RS_SQLite_managerInfo and
  RS_SQLite_getException, thanks to a patch from Andrew Runnalls

# Version 0.9-1

- SQLite header files needed to compile SQLite extension functions are
  now made available by RSQLite. Packages can bundle SQLite extension
  functions and use LinkingTo: RSQLite in the DESCRIPTION file.

- SQLite loadable extensions are now enabled by default for new
  connections. If you wish to disallow loadable extensions for a
  given connection, loadable.extensions=FALSE to dbConnect.

# Version 0.9-0

- The SQLite driver handle validation code, is_ValidHandle, no longer
  requires the driver ID to be equal to the current process ID.
  SQLite supports multiple processes accessing the same SQLite file
  via locking (however, results are known to be unreliable on NFS).
  This change should make using RSQLite with the multicore package
  easier. For an example of the issue that the PID check causes see:
  https://stat.ethz.ch/pipermail/r-sig-hpc/2009-August/000335.html

- Refactor to use external pointers to wrap handle IDs; remove handle
  ID coerce code (e.g. as(obj@Id, "integer")). For now, the old
  scheme of storing handle IDs in an integer vector is mostly
  maintained only these integer vectors are stored in the protection
  slot of an external pointer. Using external pointers will allow the
  use of finalizer code so that, for example, unreferenced result sets
  can be cleaned up.

- Upgrade to SQLite 3.6.23.1.

- The memory management code for keeping track of database connections
  was significantly refactored. Instead of tracking connections in a
  pre-allocated array attached to the driver manager, connections are
  now managed dynamically using R's external pointers and finalizers.
  Consequences of this change are as follows:
  - There is no longer a maximum connection limit (values specified
    using the max.con argument to SQLite() are now ignored).

  - The dbGetInfo(mgr) method no longer lists open connections and
    dbListConnections will now always return an empty list. This
    functionality was only needed because one needed a reference to
    a connection in order to finalize the resource via
    dbDisconnect(). While calling dbDisconnect() is still the
    recommended approach, database connections that are no longer
    referenced by any R variables will be finalized by R's garbage
    collector.

  - The behavior of SQLiteConnection objects now follows typical R
    semantics. If no R variables reference a given connection, it
    will be finalized by R's garbage collector.

- Add support for SQLite BLOBs. You can now insert and retrieve BLOBs
  using raw vectors. For parameterized queries using
  dbSendPreparedQuery, the BLOB column must be a list. When a query
  returns a result set with a BLOB column, that column will be a list
  of raw vectors. Lists as columns in data.frames work for simple
  access, but may break some code that expects columns to be atomic
  vectors. A database NULL value is mapped to an R NULL value for
  BLOBs. This differs from the mapping of database NULL to NA used
  for other datatypes (there is no notion of NA for a raw vector).

- The behavior of dbDataType, sqliteDataType, and as a consequence,
  dbWriteTable has been changed to support BLOBs represented as a
  column of type list in a data.frame. Such columns were previously
  mapped to a TEXT column in SQLite and are not mapped to BLOB.

- RSQLite now depends on R >= 2.10.0.

# Version 0.8-4

- Fix a memory leak in bound parameter management and resolve a
  missing PROTECT bug that caused spurious crashes when performing
  many prepared queries.

- Improve internal memory handling for prepared queries. Use
  R_PreserveObject/R_ReleaseObject instead of the protection stack to
  manage parameter binding. Logical vectors are now properly coerced
  to integer vectors and Rf_asCharacterFactor is used to convert
  factors in bind data.

- RSQLite now requires DBI >= 0.2-5

- There is now a fairly comprehensive example of using prepared
  queries in the man page for dbSendQuery-methods.

- Upgrade to SQLite 3.6.21 => 3.6.22 (minor bug fixes).

- Use sqlite3_prepare_v2 throughout, remove workaround code needed for
  legacy sqlite3_prepare behavior.

- Add name space unload hook to unload RSQLite.so.

- Enable full-text search module by default. See
  https://www.sqlite.org/fts3.html for details on this SQLite
  module.

- Add support for prepared queries that involve a SELECT. This was
  previously unsupported. SELECT queries can now be used with
  dbSendPreparedQuery. The return value is the same as rbind'ing the
  results of the individual queries. This means that parameters that
  return no results are ignored in the result.

# Version 0.8-3

- Enable RTree module for the Windows build. The configure script is
  not run on Windows, options are set directly in src/Makevars.win.

# Version 0.8-2

- Changes to support WIN64

# Version 0.8-1

- sqliteFetch now returns a data.frame with the expected number of
  columns when a query returns zero rows. Before, a 0 x 0 data.frame
  was returned regardless of the number of columns in the original
  query. The change will be seen in calls to fetch and dbGetQuery for
  queries that return no result rows.

- sqliteCopyDatabase has been refactored to support copying to either
  a file or an open and empty database connection. This makes it
  possible to transfer a disk based database to an in-memory based
  database. The changes to sqliteCopyDatabase are NOT BACKWARDS
  COMPATIBLE: the return value is now NULL (an error is raised if the
  copying fails) and the argument names have been changed to 'from'
  and 'to'. As this was a newly added feature that uses an
  experimental SQLite API, I decided to disregards compatibility.

- Calling dbSendPreparedQuery with a non-NULL bind.data that has zero
  rows or zero columns is now an error.

# Version 0.8-0

- Upgrade to SQLite 3.6.21

- Apply some code and Rd cleanups contributed by Mattias Burger.
  Avoid partial argument name matching, use TRUE/FALSE not T/F and
  improve Rd markup.

- Integrate RUnit unit tests so that they run during R CMD check.
  Small improvements to make the tests run more quietly. You can run
  the unit tests by calling RSQLite:::.test_RSQLite() (require latest
  version of the RUnit package). Also had to disable some unit tests
  on Windows. Investigation of details is on the TODO list.

- Add sqliteCopyDatabase, a function that uses SQLite's online backup
  API to allow a specified database to be copied to a file. This can
  be used to create a file copy of an in memory database.

- Increase the default max connections from 16 to 200 in SQLite().
  Connections to SQLite are inexpensive and there is no longer any
  hard-coded limit to the number of connections you can have.
  However, memory is allocated at driver initialization time based on
  the maximum, so it is best not to use very large values unless you
  really need the connections.

- sqliteTransactionStatement, which is used by dbCommit, dbRollback,
  and dbBeginTransaction, now passes silent=TRUE to try() to suppress
  error messages. Without this, code that could otherwise handle a
  failed commit gracefully had no way to suppress the error message.
  You can use dbGetException to see the error when
  sqliteTransactionStatement returns FALSE.

- dbConnect/sqliteNewConnection now throws an error if dbname argument
  is NA. Previously, if as.character(NA) was provided, a database
  with filename "NA" was created.

- dbConnect/sqliteNewConnection now accepts two new arguments:

  flags:
  provides additional control over connetion details. For
  convenience, you can specify one of SQLITE_RWC (default),
  SQLITE_RW, or SQLITE_RO to obtain a connection in
  read/write/create, read/write, or read only mode, respectively.
  See http://sqlite.org/c3ref/open.html for details.
  vfs:
  controls the virtual filesystem used by SQLite. The default,
  NULL, lets SQLite select the appropriate vfs for the system.
  You can specify one of "unix-posix", "unix-afp", "unix-flock",
  "unix-dotfile", or "unix-none". For details, see
  https://www.sqlite.org/compile.html. This functionality is only
  fully available on OSX. On non-OSX Unix, you can use
  unix-dotfile and unix-none. None of these modules are available
  on Windows where a non-NULL values of the vfs argument will be
  ignored with a warning.

# Version 0.7-3

- Use the default value for SQLITE_MAX_SQL_LENGTH which has now been
  significantly increased over the value of 2 million that we had set
  in 2008.

- Fix some Rd cross references in the documentation.

# Version 0.7-2

- Fixed some partial argument matching warnings. Thanks to Matthias
  Burger for reporting and sending a patch.

- Added dbBuildTableDefinition to exports per user request.

# Version 0.7-1

- Upgraded included SQLite from 3.6.0 to 3.6.4

- Old news is now in ONEWS. Taking a fresh start with this NEWS file
  to keep better track of changes on a per-release basis.

- Added a HACKING file where we will add notes about how to do
  development on RSQLite.

# Version 0.4-12

- Fix bug in dbListTables for empty databases

# Version 0.4-11

- Implemented dbCommit() and dbRollback(). There is also a new
  generic method dbBeginTransaction(), which begins a transaction.
  Note that this is an extension to the DBI interface.

- Update to the SQLite 3 API for fetching records. This means that
  the records are pulled from the database as required, and not
  cached in memory as was previously done.

- Added generic methods dbSendPreparedQuery() and dbGetPreparedQuery()
  which are similar to dbSendQuery() and dbGetQuery(), but take an
  extra "bind.data" parameter, which is a data frame. The statement
  is assumed to contain bind variables. Bind variables are either
  for a column name (":name" or "@name") or for a column index ("?")
  in the data frame. See http://sqlite.org/capi3ref.html for more details.

  dbGetPreparedQuery(con, "INSERT INTO table1 VALUES (:col1)",
  data.frame(col1=c(1, 2)) )

  Each bind variable in the query has to be bound only once, either via
  named or positional parameters. If it is not bound or is bound more
  than once (due to a mix or positional/named parameters) an error is
  thrown. Any extra columns in the data frame are ignored.

  If you are having a lot of string parameters, use stringsAsFactors=FALSE
  when creating the bind.data data.frame instance. You can also use I().

- Added experimental sqliteQuickColumn function that retrieves an entire
  column from a specified table as quickly as possible.

- The SQLite driver has a new logical parameter "shared.cache" to
  enable the shared-cache mode, which allows multiple connections
  to share a single data and schema cache. See
  https://www.sqlite.org/sharedcache.html

# Version 0.4-9

- Upgraded to SQLite 3.3.8

- Use .SQLitePkgName instead of hard-coding the package name when
  using .Call

- dbConnect() now has a logical parameter "loadable.extensions"
  which will allow loading of extensions. See the Loadable
  Extensions documentation:
  https://www.sqlite.org/cvstrac/wiki?p=LoadableExtensions

# Version 0.4-4

- Upgraded to SQLite 3.3.7

- Default when building from source is now to compile the included
  version of SQLite and link to it statically

- Fixed unclosed textConnections

# Version 0.4-1

- Added a method for dbWriteTable to write table from a text file, e.g.,
  dbWriteTable(con, "tablename", "filename")

- Fixed problems exporting/importing NA's (thanks to Ronggui Huang for
  a very clear bug report).

- Fixed double free() in the C code, a tiny memory leak, and configure now
  builds sqlite properly on 64-bit linux (thanks to Seth Falcon for these).

- dbConnect() now accepts values for the "cache_size" and "synchronous"
  PRAGMAs ("synchronous" defaults to 0 or "off") to improve
  performance (thanks to Charles Loboz for pointing these out, see the
  file "rsqlitePerf.txt").

# Version 0.4-0

- First attempt at using the new SQLite Version 3 API. This version
  is a bridge to the new API, but it does not make available the new
  capabilities (e.g., prepared statements, data bindings, etc.) but
  prepares us for those new features.

- Clean up some installation code (mainly to make it easy to automatically
  build on Windows, as per Kurt Hornik and Uwe Ligges suggestions).

- Fixed bug that ignored "fetch.default.rec" in SQLite()/dbDriver()
  (as reported by Duncan Murdoch)

- Fixed bug in dbReadTable() that was not recognizing "row.names" in its
  default, thus it now re-creates a data.frame that has been exported
  with dbWriteTable().

- Fixed bug where dbListTables was not listing views (as reported by
  Doug Bates).

- Added code in "configure.in" to determine CC/CFLAGS used in compiling R
  (as suggested by Brian D. Ripley to get it to compile on 64-bit machines).
  As of today, I can't test this myself.

# Version 0.3-5

- Documentation typos, trivial packaging changes, as per CRAN maintainer
  request.

# Version 0.3-4

- Fixed documentation typos.

# Version 0.3-3

- Minor fixes to accommodate R 1.8.0 changes to data.frame subsetting.

- Updated the documentation to use 1.8.0 new S4-style method documentation.

- Updated to SQLite to the latest 2.8.6 (included with RSQLite).

- Added file NAMESPACE.future to prepare for namespace implementation
  at some future release.

# Version 0.3-2

- Ported to Windows. It now installs fine under Windows with

  Rcmd INSTALL RSQLite_0.3-2.tar.gz

  (there's also a binary RSQLite_0.3-2.zip)

- Added code to verify that the SQLite library versions used for
  compilation and at runtime agree.

- Added source sqlite-2.8.3.

- Fixed minor documentation errors and removed the DBI.pdf documentation
  file, which is included in the required DBI package.

- The package now installs as a binary image by default (use the --no-save
  argument to R CMD INSTALL to override this).

# Version 0.3-1

- Moved the implementation to version 4 style classes, and it now
  it is fully compliant with the DBI 0.1-3.

- Simplified the core helper R/SQLite functions (w. prefix "sqlite")
  following the ROracle model.

- Updated to sqlite version 2.7.1 (note that if you have an sqlite
  database file from a version prior to 2.6 you'll need to update
  it -- for details see https://www.hwaic.com/sw/sqlite).

# Version 0.2-1

- Worked mostly in the configuration; added the --enable-sqlite and
  --with-sqlite arguments to have the RSQLite configuration also install
  SQLite or locate it, respectively.

# Version 0.1-1

- First implementation -- used the RS-DBI.[ch] code (which is the core
  connection/cursor manager) "as is" and modified the RS-MySQL.[hc],
  (which sits directly on top of the MySQL C API) and replace the
  MySQL API calls with SQLite API calls. This was pretty easy, except
  for the fact that the SQLite API is so minimal (3, yes, 3 C functions)
  with no support for connections, result set (cursors), data types,
  meta-data -- nothing. So I had to simulate all this. (Actually it
  wasn't too bad).
