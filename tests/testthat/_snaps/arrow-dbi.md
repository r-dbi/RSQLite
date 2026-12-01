# a result of dbSendQueryArrow() is fetched as Arrow arrays only

    Code
      dbFetch(res@result)
    Condition
      Error:
      ! Can't fetch a result as a data frame that is fetched as Arrow arrays.
      i Fetch each result in one way only, or send the query again.

