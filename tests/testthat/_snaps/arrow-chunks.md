# a result fetched as Arrow arrays can't be fetched as a data frame

    Code
      dbFetch(res)
    Condition
      Error in `dbFetch()`:
      ! Can't fetch a result as a data frame that is fetched as Arrow arrays.
      i Fetch each result in one way only, or send the query again.

# a result fetched as a data frame can't be fetched as Arrow arrays

    Code
      fetch_arrow_chunk(res)
    Condition
      Error:
      ! Can't fetch a result as Arrow arrays that is fetched as a data frame.
      i Fetch each result in one way only, or send the query again.

