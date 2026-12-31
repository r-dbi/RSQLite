# arguments that are missing or don't fit fail before any change

    Code
      dbWriteTableArrow(con, c("t", "u"), df)
    Condition
      Error in `dbWriteTableArrow()`:
      ! `name` must be the name of a single table.
    Code
      dbAppendTableArrow(con, "t", nanoarrow::as_nanoarrow_array(1:3))
    Condition
      Error in `dbAppendTableArrow()`:
      ! `value` must be an Arrow stream of struct arrays with at least one column.
    Code
      dbCreateTableArrow(con, "u", nanoarrow::na_struct(list()))
    Condition
      Error in `dbCreateTableArrow()`:
      ! `value` must have an Arrow schema of a struct type with at least one field.
    Code
      dbWriteTableArrow(con, "t", df)
    Condition
      Error in `dbWriteTableArrow()`:
      ! Table `t` exists in database, and both `overwrite` and `append` are `FALSE`.

