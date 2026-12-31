#' @include SQLiteResult.R
NULL

#' Class SQLiteResultArrow (and Arrow methods)
#'
#' @description
#' [DBI::dbSendQueryArrow()] creates an object of class SQLiteResultArrow,
#' a subclass of [DBIResultArrow-class].
#' [DBI::dbFetchArrowChunk()], [DBI::dbFetchArrow()] and [DBI::dbGetQueryArrow()]
#' read its rows into Arrow arrays directly, without building data frames first.
#' They return objects of the \pkg{nanoarrow} package,
#' which converts them, for instance with `as.data.frame()`,
#' and passes them on to other Arrow libraries.
#' The "Usage" section lists the methods overridden by \pkg{RSQLite}.
#'
#' @section Types:
#' The first chunk of an execution decides the Arrow type of each column
#' by its first value that is not `NULL`:
#' integers for an integer, double for a real, utf8 for text, and binary for a blob.
#' A column of only `NULL` values takes the type of its declared affinity,
#' int32 for `INTEGER`, or the null type without one, as for an expression.
#' With `extended_types = TRUE` in [DBI::dbConnect()],
#' a column declared `DATE`, `TIME`, `DATETIME` or `TIMESTAMP`
#' is date32, time64\[us\] or timestamp\[us, UTC\].
#'
#' A column of integers is int32 if every integer of the first chunk fits into 32 bits,
#' as [DBI::dbFetch()] returns an R integer then.
#' Otherwise, its type follows the `bigint` argument of [DBI::dbConnect()],
#' as `dbFetch()` does: int64 for `"integer64"`, the default,
#' int32 with `NULL` for the values beyond its range for `"integer"`,
#' double for `"numeric"`, and utf8 with the digits of the integers for `"character"`.
#' A real in the first chunk makes the column double instead.
#'
#' Later chunks keep the types of the first.
#' This is the cost of int32 by default, and a change from DBI's default methods,
#' which converted the data frames of `dbFetch()` and kept such values:
#' an integer beyond 32 bits that comes after the first chunk
#' is `NULL` in an int32 column, with a warning,
#' and a real there is truncated toward zero, with a warning,
#' where `dbFetch()` would return the rows of that fetch as `integer64` or double.
#' A cast in SQL, such as `CAST(x AS REAL)`, avoids this for a column that may hold such values.
#' A value that its column's type changes or can't hold,
#' such as text in an integer column or text that is not valid UTF-8 in a utf8 column,
#' is converted or `NULL`,
#' with one warning for each column and kind of change in a chunk,
#' as [DBI::dbFetch()] warns about the values it converts.
#'
#' @section Requested types:
#' The `schema` argument of `dbSendQueryArrow()`, `dbGetQueryArrow()` and `dbReadTableArrow()`
#' requests the Arrow types of the columns instead of the types that the first chunk infers.
#' It takes a `nanoarrow_schema` of a struct type,
#' or any object that [nanoarrow::as_nanoarrow_schema()] converts to one,
#' such as a schema of the \pkg{arrow} package.
#' Fields with names request the types of the columns of these names, in any order,
#' and the other columns keep the types that the first chunk infers.
#' Fields that all have empty names, such as those of `nanoarrow::na_struct(list(nanoarrow::na_int8()))`,
#' request the types of all columns by position, one field for each column;
#' a column without a name, as of `SELECT 1 AS ""`, can only be requested by position.
#' A schema fails with an error if some fields have names and others don't,
#' if two fields have the same name,
#' if a field names a column that the result doesn't have or has more than once,
#' or if its fields without names aren't one for each column.
#' Only the types of the fields count:
#' the columns keep their names and are always nullable,
#' and the nullability and metadata of the schema and its fields are ignored.
#'
#' A requested type replaces the rules of the "Types" section for its column,
#' including int32 for integers that fit, `bigint` and the declared type:
#' a column of small integers requested as int64 is int64.
#' Besides the types that the first chunk infers,
#' a column can be requested as int8, int16, int32, int64, uint8, uint16, uint32, uint64,
#' bool, float, large_utf8, large_binary, date64,
#' time32 in seconds or milliseconds, time64 in microseconds or nanoseconds,
#' and timestamp and duration in any unit, a timestamp with any time zone or none.
#' The values are converted as in later chunks, with a warning for each column and kind of change:
#' integer types truncate reals toward zero and read text as its leading integer, as `CAST()` does,
#' and give `NULL` beyond their range, also for negative values in unsigned types;
#' bool takes 0 as false and 1 as true, and other integers are beyond its range;
#' float takes the nearest float.
#' Dates, times, timestamps and durations read text and numbers as `dbFetch()` reads them
#' with `extended_types = TRUE`, in their unit.
#' The time zone of a timestamp is only metadata:
#' its values are the time since 1970-01-01 00:00:00 UTC,
#' text without an offset is read as UTC, and text with one is shifted to UTC.
#' large_utf8 and large_binary have no byte limit per chunk.
#' Other types, such as half float, decimals, dictionaries, nested and extension types, fail with an error.
#'
#' These checks run before any row is read,
#' and their errors have the class `RSQLite_error_schema` and the call of the method:
#' `dbSendQueryArrow()` and `dbGetQueryArrow()` leave no open result when they fail.
#' The result keeps the requested types, not the schema, which can be released.
#' They hold for every fetch of the result,
#' also for a new execution after [DBI::dbBind()],
#' and [DBI::dbColumnInfo()] returns the R types that nanoarrow converts them to.
#' Fields with names are matched to the positions of the columns when the types are requested,
#' so a later execution of a statement that SQLite prepares again after a change of the database schema
#' takes the types by these positions.
#' `dbFetchArrow()` and `dbFetchArrowChunk()` take a `schema` too,
#' which replaces the requested types for this and the later fetches of the result.
#' Once the first chunk of an execution has fixed the types,
#' it must request these types for the columns it names.
#' While a stream of the execution exists before that,
#' it must request the types that the stream reads with, for every column.
#' A stream that is dropped without being released counts until the garbage collector releases it,
#' so release unused streams with `stream$release()` before requesting other types.
#' A refused schema leaves the result and its requested types as they were.
#'
#' @section Chunks and streams:
#' `dbFetchArrowChunk()` returns the next chunk of at most 65536 rows
#' as a `nanoarrow_array` of a struct type,
#' and a chunk of zero rows with the same types once the result is complete.
#'
#' `dbFetchArrow()` returns a `nanoarrow_array_stream` over the remaining rows of the result.
#' The stream is lazy: it reads chunks of at most 65536 rows from SQLite
#' only as its consumer asks for them,
#' and reading its schema reads the first chunk, which decides the types.
#' Until the stream has been read to its end,
#' [DBI::dbHasCompleted()] returns `FALSE`,
#' and [DBI::dbGetRowCount()] counts the rows that the stream has handed out.
#' `dbFetchArrowChunk()`, the stream of `dbFetchArrow()` and any further stream
#' read the rows of the result through one cursor:
#' each takes the rows after those that the others have taken,
#' and no row comes twice.
#'
#' A thread other than R's main thread may read the stream,
#' as the scanners of the arrow package do;
#' R's calls on the result fail at once meanwhile.
#' The warnings about the values of the chunks read there come on R's main thread, once,
#' with the stream's next chunk read there,
#' or before R's next call on the result or on another result of its connection,
#' such as `dbFetchArrowChunk()`, `dbHasCompleted()` or `dbClearResult()`.
#' For a result that R no longer holds, as with `dbGetQueryArrow()`,
#' the connection keeps them, and they come before R's next query on the connection,
#' at R's next call on one of its results,
#' after [DBI::dbDisconnect()] has closed it,
#' or when R's main thread releases a stream of the connection,
#' also by the garbage collector, which reports them as top-level warnings;
#' whichever comes first.
#' They are lost if none of these comes,
#' as when R drops the connection without another call
#' and the stream is released on another thread,
#' or when the stream is released on another thread after `dbDisconnect()`.
#' The warnings name the column, not the statement,
#' and they can surface at a call that has nothing to do with the stream.
#' Before a query, a warning that `options(warn = 2)` or a handler turns into an error
#' fails the query before it runs, and the next query runs as usual;
#' in `dbDisconnect()`, the connection is closed first.
#' Raised during a release, which can't fail, such a warning is dropped,
#' and an exiting handler around the release, as of `tryCatch(warning = )`, doesn't run.
#'
#' The stream reads the result as it is when the stream is created:
#' [DBI::dbBind()] and [DBI::dbClearResult()] end the stream,
#' and its next read fails with an error that says so.
#' Read the stream to its end before clearing the result,
#' or use `dbGetQueryArrow()`, which leaves the result to the stream.
#' An error while the stream reads, such as an error of SQLite,
#' fails that read and every later one,
#' with its message in the error of the consumer.
#' `dbFetchArrowChunk()` raises such an error as an `RSQLite_error`,
#' see [RSQLite-conditions].
#'
#' A result of `dbSendQueryArrow()` is fetched as Arrow arrays only.
#' [DBI::dbFetch()] on it converts the whole stream of `dbFetchArrow()`
#' to a data frame, which DBI supports only for `n = -1`.
#' A data-frame fetch of the underlying [SQLiteResult-class] fails
#' with an error of class `RSQLite_error_fetch_kind`.
#'
#' @section Lifetime of the stream of `dbGetQueryArrow()`:
#' `dbGetQueryArrow()` returns the lazy stream of `dbFetchArrow()`.
#' Instead of clearing the result, which would end the stream before it is read,
#' it hands the result over to the stream.
#' The connection no longer counts the result as open:
#' other queries on the connection don't close it,
#' and [DBI::dbDisconnect()] doesn't warn about it.
#' The stream finalizes the statement once it has been read to its end,
#' has failed, or has been released,
#' by its consumer or by R's garbage collector.
#' Until then, the statement keeps its read lock on the database,
#' so that other connections can't write to it,
#' and a disconnected connection stays open for the stream.
#' Read or release such a stream soon.
#'
#' @section Parameters:
#' The `params` argument of `dbSendQueryArrow()` and `dbGetQueryArrow()`
#' binds a list or a data frame as [DBI::dbBind()] does.
#' Any other value, such as a `nanoarrow_array_stream`,
#' binds the rows that [nanoarrow::as_nanoarrow_array_stream()] makes of it,
#' as [DBI::dbBindArrow()] does.
#'
#' `dbBindArrow()` binds the rows of a stream of struct arrays,
#' one parameter set for each row,
#' with the placeholders taking the columns by name or by position as for `dbBind()`.
#' The values bind as `dbBind()` binds the data frame that nanoarrow makes of the stream,
#' except that uint32, int64 and uint64 values bind as integers,
#' and a null row of a struct array binds `NULL` to every placeholder.
#' While another result of the connection is reading,
#' the stream is read to its end before the bind,
#' so that it can't read the database that the bind may change.
#'
#' `dbColumnInfo()` returns the name of each column and the type of the R vector
#' that nanoarrow converts its Arrow type to, as `as.data.frame()` of the stream gives it,
#' such as `"integer"` for int32, `"double"` for int64 and double, `"character"` for utf8,
#' `"blob"` for binary, and `"logical"` for the null type.
#' It reads the first chunk if no fetch has, as the schema of a stream does,
#' and the next fetch returns that chunk.
#'
#' @section Writing tables:
#' `dbCreateTableArrow()` creates a table with a column for each field of the Arrow schema of `value`.
#' The SQLite types of the columns are those that [DBI::dbCreateTable()] gives the columns
#' of the data frame that nanoarrow converts the schema to,
#' as DBI's default method does, with `DATE`, `TIME` and `TIMESTAMP` for dates, times and timestamps
#' with `extended_types = TRUE` in [DBI::dbConnect()].
#' Unlike there, uint32, int64 and uint64 fields, also as the values of a dictionary,
#' are `INTEGER` rather than `REAL`,
#' as `dbBindArrow()` binds their values as integers.
#'
#' `dbAppendTableArrow()` inserts the rows of a stream of struct arrays
#' into the columns of the table that its fields name,
#' with one prepared `INSERT` that binds the stream as `dbBindArrow()` does,
#' and returns the number of rows inserted.
#' A stream with a field of a type that `dbBindArrow()` can't bind, such as a decimal,
#' is inserted as DBI's default method inserts it:
#' through the data frame that nanoarrow converts each chunk to,
#' but with 64-bit integers as `integer64`, which keeps their values.
#' `dbWriteTableArrow()` creates, overwrites or appends to the table
#' as [DBI::dbWriteTable()] does for a data frame.
#'
#' `dbAppendTableArrow()` and `dbWriteTableArrow()` run in a savepoint:
#' if the stream or SQLite fails, also after some rows have been inserted or when the commit fails,
#' the database is left as it was, with no transaction left open by the call,
#' and the error is raised.
#' A transaction of the caller stays open, unless SQLite has rolled it back itself,
#' as for `ON CONFLICT ROLLBACK`.
#' DBI's default `dbAppendTableArrow()` appended each chunk on its own,
#' and kept the chunks before a failure.
#' While another result of the connection is reading, such as the stream of [DBI::dbReadTableArrow()],
#' the stream is read to its end first, as for `dbBindArrow()`,
#' before the first row is inserted and before `dbWriteTableArrow()` drops a table to overwrite it,
#' so that a stream of the table that is written inserts the rows that were there before.
#' The methods refuse arguments that they don't use, such as `field.types`,
#' where DBI's default methods ignored most of them.
#'
#' @param conn An [SQLiteConnection-class] object.
#' @param name The name of the table, passed on to [DBI::dbQuoteIdentifier()].
#'   `dbReadTableArrow()` reads all rows and columns of the table as `dbGetQueryArrow()` does.
#' @param value For `dbAppendTableArrow()` and `dbWriteTableArrow()`,
#'   a `nanoarrow_array_stream` of struct arrays or an object that nanoarrow converts to one,
#'   such as a data frame;
#'   for `dbCreateTableArrow()`, also a `nanoarrow_schema`.
#' @param append,overwrite,temporary For `dbWriteTableArrow()`,
#'   whether to append to an existing table, to overwrite it, and whether a new table is temporary,
#'   as for [DBI::dbWriteTable()]; `temporary` also for `dbCreateTableArrow()`.
#' @param statement A character string containing SQL.
#' @param params For `dbSendQueryArrow()` and `dbGetQueryArrow()`,
#'   parameters for the placeholders of `statement`, or `NULL`, see the "Parameters" section;
#'   for `dbBindArrow()`, a `nanoarrow_array_stream` or an object that nanoarrow converts to one.
#' @param res,dbObj,object An SQLiteResultArrow object, or an [SQLiteResult-class] object for `dbBindArrow()`.
#' @param schema For `dbSendQueryArrow()`, `dbGetQueryArrow()`, `dbReadTableArrow()`, `dbFetchArrow()` and `dbFetchArrowChunk()`,
#'   the Arrow types to request for the columns of the result,
#'   as a `nanoarrow_schema` of a struct type or an object that nanoarrow converts to one,
#'   or `NULL` to request none, see the "Requested types" section.
#' @param immediate For `dbSendQueryArrow()` and `dbGetQueryArrow()`, ignored:
#'   SQLite runs every query through a prepared statement, as for [DBI::dbSendQuery()].
#' @param ... Not used; the methods that read or write tables, send queries or fetch refuse arguments here.
#'
#' @seealso
#' The corresponding generic functions
#' [DBI::dbSendQueryArrow()], [DBI::dbFetchArrow()], [DBI::dbFetchArrowChunk()],
#' [DBI::dbGetQueryArrow()], [DBI::dbReadTableArrow()], [DBI::dbBindArrow()],
#' [DBI::dbCreateTableArrow()], [DBI::dbAppendTableArrow()], and [DBI::dbWriteTableArrow()].
#'
#' @return
#' `dbSendQueryArrow()` returns an object of class SQLiteResultArrow.
#' `dbFetchArrowChunk()` returns a `nanoarrow_array`.
#' `dbFetchArrow()`, `dbGetQueryArrow()` and `dbReadTableArrow()` return a `nanoarrow_array_stream`.
#' `dbBindArrow()` returns the result object, invisibly.
#' `dbCreateTableArrow()` and `dbWriteTableArrow()` return `TRUE`, invisibly.
#' `dbAppendTableArrow()` returns the number of rows inserted.
#' `dbIsValid()` returns a logical scalar.
#' `dbColumnInfo()` returns a data frame with the columns `name` and `type`.
#' `show()` is called for its side effect of printing and returns `NULL`, invisibly.
#'
#' @examples
#' con <- dbConnect(SQLite())
#' dbWriteTable(con, "mtcars", mtcars)
#'
#' @examplesIf requireNamespace("nanoarrow", quietly = TRUE)
#' stream <- dbGetQueryArrow(con, "SELECT mpg, cyl FROM mtcars WHERE cyl = ?", params = list(4))
#' head(as.data.frame(stream))
#'
#' res <- dbSendQueryArrow(con, "SELECT * FROM mtcars")
#' chunk <- dbFetchArrowChunk(res)
#' nrow(as.data.frame(chunk))
#' dbHasCompleted(res)
#' dbClearResult(res)
#'
#' # Requested types, by name; the other columns are inferred
#' stream <- dbGetQueryArrow(
#'   con,
#'   "SELECT mpg, cyl, gear FROM mtcars",
#'   schema = nanoarrow::na_struct(list(cyl = nanoarrow::na_int8(), mpg = nanoarrow::na_float()))
#' )
#' stream$get_schema()
#' stream$release()
#'
#' stream <- dbGetQueryArrow(con, "SELECT mpg, cyl FROM mtcars WHERE cyl = 4")
#' dbWriteTableArrow(con, "small", stream)
#' dbAppendTableArrow(con, "small", data.frame(mpg = 30, cyl = 4))
#' dbGetQuery(con, "SELECT count(*) FROM small")
#'
#' @examples
#' dbDisconnect(con)
#' @export
setClass("SQLiteResultArrow",
  contains = "DBIResultArrow",
  slots = list(
    result = "SQLiteResult",
    # `schema`: the column types that the fetches request, see request_arrow_schema()
    request = "environment"
  )
)

# The number of rows of a chunk of dbFetchArrowChunk() and dbFetchArrow()
arrow_chunk_rows <- 65536L

# Binds `params` to the SQLiteResult `res` as `dbSendQueryArrow(params = )` does:
# a list, such as a data frame, as dbBind() binds it,
# anything else through nanoarrow as dbBindArrow() binds it.
bind_arrow_params <- function(res, params) {
  if (is.list(params)) {
    dbBind(res, params)
  } else {
    dbBindArrow(res, params)
  }
}
