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

# show() raises nothing while another thread reads

    Code
      res
    Output
      <SQLiteResultArrow>
        SQL  WITH RECURSIVE s(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM s WHERE x < 10) SELECT x FROM s
        ROWS in use by another thread

