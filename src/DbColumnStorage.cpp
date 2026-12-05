#include <cpp11.hpp>
#include <memory>
#include "pch.h"
#include "DbColumnStorage.h"
#include "DbColumnDataSource.h"
#include "integer64.h"

DbColumnStorage::DbColumnStorage(
  DATA_TYPE dt_,
  const R_xlen_t capacity_,
  const int n_max_,
  const DbColumnDataSource& source_
)
    : i(0), dt(dt_), n_max(n_max_), source(source_) {
  data = allocate(get_new_capacity(capacity_), dt);
}

DbColumnStorage::~DbColumnStorage() {}

DbColumnStorage* DbColumnStorage::append_col() {
  if (source.is_null()) {
    return append_null();
  }
  return append_data();
}

DATA_TYPE DbColumnStorage::get_item_data_type() const {
  return source.get_data_type();
}

DATA_TYPE DbColumnStorage::get_data_type() const {
  if (dt == DT_UNKNOWN) {
    return source.get_decl_data_type();
  }
  return dt;
}

SEXP DbColumnStorage::allocate(const R_xlen_t length, DATA_TYPE dt) {
  SEXPTYPE type = sexptype_from_datatype(dt);
  cpp11::sexp class_ = class_from_datatype(dt);

  SEXP ret = PROTECT(Rf_allocVector(type, length));
  if (!Rf_isNull(class_)) {
    Rf_setAttrib(ret, R_ClassSymbol, class_);
  }
  ret = set_attribs_from_datatype(ret, dt);
  UNPROTECT(1);
  return ret;
}

int DbColumnStorage::copy_to(SEXP x, DATA_TYPE dt, const int pos) const {
  R_xlen_t n = Rf_xlength(x);
  int src, tgt;
  R_xlen_t capacity = get_capacity();
  for (src = 0, tgt = pos; src < capacity && src < i && tgt < n; ++src, ++tgt) {
    copy_value(x, dt, tgt, src);
  }

  for (; src < i && tgt < n; ++src, ++tgt) {
    fill_default_value(x, dt, tgt);
  }

  return src;
}

R_xlen_t DbColumnStorage::get_capacity() const {
  return Rf_xlength(data);
}

R_xlen_t DbColumnStorage::get_new_capacity(
  const R_xlen_t desired_capacity
) const {
  if (n_max < 0) {
    const R_xlen_t MIN_DATA_CAPACITY = 100;
    return std::max(desired_capacity, MIN_DATA_CAPACITY);
  } else {
    return std::max(desired_capacity, R_xlen_t(1));
  }
}

DbColumnStorage* DbColumnStorage::append_null() {
  if (i < get_capacity()) {
    fill_default_value();
  }
  ++i;
  return this;
}

void DbColumnStorage::fill_default_value() {
  fill_default_value(data, dt, i);
}

DbColumnStorage* DbColumnStorage::append_data() {
  if (dt == DT_UNKNOWN) {
    return append_data_to_new(dt);
  }
  if (i >= get_capacity()) {
    return append_data_to_new(dt);
  }
  DATA_TYPE new_dt = source.get_data_type();
  if (dt == DT_INT && new_dt == DT_INT64) {
    return append_data_to_new(DT_INT64);
  }
  if (dt == DT_INT && new_dt == DT_REAL) {
    return append_data_to_new(DT_REAL);
  }
  // SQLite converts a value of another type, such as text,
  // to a 64-bit integer, which may not fit in 32 bits (#957).
  if (dt == DT_INT && new_dt != DT_INT) {
    const int64_t value = source.fetch_int64();
    if (DbColumnDataSource::needs_64_bit(value)) {
      return append_data_to_new(DT_INT64);
    }
    // The value fetch_int() would return, without converting the text again.
    INTEGER(data)[i] = static_cast<int>(value);
    ++i;
    return this;
  }

  fetch_value();
  ++i;
  return this;
}

DbColumnStorage* DbColumnStorage::append_data_to_new(DATA_TYPE new_dt) {
  if (new_dt == DT_UNKNOWN) {
    new_dt = source.get_data_type();
  }

  R_xlen_t desired_capacity = (n_max < 0) ? (get_capacity() * 2) : (n_max - i);

  // Own the new storage until the value is in it:
  // converting the value can raise a warning that a handler turns into an
  // error, which unwinds past this frame before the caller takes ownership.
  std::unique_ptr<DbColumnStorage> spillover(
    new DbColumnStorage(new_dt, desired_capacity, n_max, source)
  );
  DbColumnStorage* ret = spillover->append_data();
  // The new storage can itself spill over without taking the value,
  // for example a full integer storage that meets a real value.
  // The caller then owns only the storage returned,
  // and the empty one in between is deleted here.
  if (ret == spillover.get()) {
    spillover.release();
  }
  return ret;
}

void DbColumnStorage::fetch_value() {
  switch (dt) {
  case DT_BOOL:
    LOGICAL(data)[i] = source.fetch_bool();
    break;

  case DT_INT:
    INTEGER(data)[i] = source.fetch_int();
    break;

  case DT_INT64:
    INTEGER64(data)[i] = source.fetch_int64();
    break;

  case DT_REAL:
    REAL(data)[i] = source.fetch_real();
    break;

  case DT_STRING:
    SET_STRING_ELT(data, i, source.fetch_string());
    break;

  case DT_BLOB:
    SET_VECTOR_ELT(data, i, source.fetch_blob());
    break;

  case DT_DATE:
    REAL(data)[i] = source.fetch_date();
    break;

  case DT_DATETIME:
    REAL(data)[i] = source.fetch_datetime_local();
    break;

  case DT_DATETIMETZ:
    REAL(data)[i] = source.fetch_datetime();
    break;

  case DT_TIME:
    REAL(data)[i] = source.fetch_time();
    break;

  default:
    cpp11::stop("NYI");
  }
}

SEXPTYPE DbColumnStorage::sexptype_from_datatype(DATA_TYPE dt) {
  switch (dt) {
  case DT_UNKNOWN:
    return NILSXP;

  case DT_BOOL:
    return LGLSXP;

  case DT_INT:
    return INTSXP;

  case DT_INT64:
    return INT64SXP;

  case DT_REAL:
  case DT_DATE:
  case DT_DATETIME:
  case DT_DATETIMETZ:
  case DT_TIME:
    return REALSXP;

  case DT_STRING:
    return STRSXP;

  case DT_BLOB:
    return VECSXP;

  default:
    cpp11::stop("Unknown type %d", dt);
  }
}

cpp11::sexp DbColumnStorage::class_from_datatype(DATA_TYPE dt) {
  switch (dt) {
  case DT_INT64:
    return cpp11::writable::strings({ "integer64" });

  case DT_DATE:
    return cpp11::strings(cpp11::as_sexp(cpp11::r_string("Date")));

  case DT_DATETIME:
  case DT_DATETIMETZ:
    return cpp11::strings({ "POSIXct", "POSIXt" });

  default:
    return R_NilValue;
  }
}

SEXP DbColumnStorage::set_attribs_from_datatype(SEXP x, DATA_TYPE dt) {
  switch (dt) {
  case DT_BLOB:
    return new_blob(x);

  case DT_TIME:
    return new_hms(x);

  case DT_DATETIME:
    {
      cpp11::sexp ro = x;
      ro.attr("tzone") = "UTC";
      return ro;
    }
  default:
    return x;
  }
}

SEXP DbColumnStorage::new_blob(SEXP x) {
  static cpp11::function new_blob = cpp11::package("blob")["new_blob"];
  return new_blob(x);
}

SEXP DbColumnStorage::new_hms(SEXP x) {
  static cpp11::function new_hms = cpp11::package("hms")["new_hms"];
  return new_hms(x);
}

void DbColumnStorage::fill_default_value(SEXP data, DATA_TYPE dt, R_xlen_t i) {
  switch (dt) {
  case DT_BOOL:
    LOGICAL(data)[i] = NA_LOGICAL;
    break;

  case DT_INT:
    INTEGER(data)[i] = NA_INTEGER;
    break;

  case DT_INT64:
    INTEGER64(data)[i] = NA_INTEGER64;
    break;

  case DT_REAL:
  case DT_DATE:
  case DT_DATETIME:
  case DT_DATETIMETZ:
  case DT_TIME:
    REAL(data)[i] = NA_REAL;
    break;

  case DT_STRING:
    SET_STRING_ELT(data, i, NA_STRING);
    break;

  case DT_BLOB:
    SET_VECTOR_ELT(data, i, R_NilValue);
    break;

  case DT_UNKNOWN:
    cpp11::stop("Not setting value for unknown data type");
  }
}

void DbColumnStorage::copy_value(
  SEXP x,
  DATA_TYPE dt,
  const int tgt,
  const int src
) const {
  if (Rf_isNull(data)) {
    fill_default_value(x, dt, tgt);
  } else {
    switch (dt) {
    case DT_BOOL:
      LOGICAL(x)[tgt] = LOGICAL(data)[src];
      break;

    case DT_INT:
      INTEGER(x)[tgt] = INTEGER(data)[src];
      break;

    case DT_INT64:
      switch (TYPEOF(data)) {
      case INTSXP:
        if (INTEGER(data)[src] == NA_INTEGER) {
          INTEGER64(x)[tgt] = NA_INTEGER64;
        } else {
          INTEGER64(x)[tgt] = INTEGER(data)[src];
        }
        break;

      case REALSXP:
        if (R_IsNA(INTEGER64(data)[src])) {
          INTEGER64(x)[tgt] = NA_INTEGER64;
        } else {
          INTEGER64(x)[tgt] = INTEGER64(data)[src];
        }
        break;
      }
      break;

    case DT_REAL:
      switch (TYPEOF(data)) {
      case INTSXP:
        if (INTEGER(data)[src] == NA_INTEGER) {
          REAL(x)[tgt] = NA_REAL;
        } else {
          REAL(x)[tgt] = INTEGER(data)[src];
        }
        break;

      case REALSXP:
        REAL(x)[tgt] = REAL(data)[src];
        break;
      }
      break;

    case DT_STRING:
      SET_STRING_ELT(x, tgt, STRING_ELT(data, src));
      break;

    case DT_BLOB:
      SET_VECTOR_ELT(x, tgt, VECTOR_ELT(data, src));
      break;

    case DT_DATE:
    case DT_DATETIME:
    case DT_DATETIMETZ:
    case DT_TIME:
      REAL(x)[tgt] = REAL(data)[src];
      break;

    default:
      cpp11::stop("NYI: default");
    }
  }
}
