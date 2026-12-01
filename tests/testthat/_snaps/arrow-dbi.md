# a result of dbSendQueryArrow() is fetched as Arrow arrays only

    Code
      dbFetch(res@result)
    Condition
      Error in `dbFetch()`:
      ! Can't fetch a result as a data frame that is fetched as Arrow arrays.
      i Fetch each result in one way only, or send the query again.

# the DBI methods for results work on an SQLiteResultArrow

    Code
      res
    Output
      <SQLiteResultArrow>
        SQL  SELECT 1 AS x, 'a' AS y
        ROWS Fetched: 0 [incomplete]

---

    Code
      res
    Output
      <SQLiteResultArrow>
      EXPIRED

