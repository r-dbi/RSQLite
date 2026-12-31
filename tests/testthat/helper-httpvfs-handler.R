# Serves `body` with `handler(req, body)` until `.local_envir` exits,
# for servers that local_http_server() cannot imitate.
# The handler returns an httpuv response
# and runs in the server process, so it can only use its arguments and base R.
# `requests()` reports the method, path and query string of each request.
local_http_handler <- function(
  handler,
  body = raw(),
  .local_envir = parent.frame()
) {
  dir <- withr::local_tempdir(.local_envir = .local_envir)
  body_path <- file.path(dir, "db.sqlite")
  writeBin(body, body_path)
  requests_path <- file.path(dir, "requests.log")
  port_path <- file.path(dir, "port")

  # The killed process leaves its session directory behind in its TMPDIR.
  server <- callr::r_bg(
    serve_http_handler,
    list(handler, body_path, requests_path, port_path),
    env = c(callr::rcmd_safe_env(), TMPDIR = dir),
    supervise = TRUE
  )
  withr::defer(server$kill(), envir = .local_envir)
  withr::local_envvar(
    no_proxy = "127.0.0.1",
    NO_PROXY = "127.0.0.1",
    .local_envir = .local_envir
  )

  deadline <- Sys.time() + 30
  while (!file.exists(port_path)) {
    if (!server$is_alive()) {
      stop("HTTP test server failed: ", server$read_all_error())
    }
    if (Sys.time() > deadline) {
      stop("HTTP test server did not start within 30 seconds")
    }
    Sys.sleep(0.05)
  }

  list(
    url = sprintf("http://127.0.0.1:%s/db.sqlite", readLines(port_path)),
    requests = function() {
      if (!file.exists(requests_path)) {
        return(character())
      }
      readLines(requests_path)
    }
  )
}

# Runs in the server process started by local_http_handler().
serve_http_handler <- function(handler, body_path, requests_path, port_path) {
  body <- readBin(body_path, "raw", file.size(body_path))

  call <- function(req) {
    cat(
      req$REQUEST_METHOD,
      " ",
      req$PATH_INFO,
      req$QUERY_STRING,
      "\n",
      file = requests_path,
      append = TRUE,
      sep = ""
    )
    res <- handler(req, body)
    if (req$REQUEST_METHOD == "HEAD") {
      # httpuv would send the body even for HEAD,
      # which corrupts the next response on a kept-alive connection.
      res$headers[["Content-Length"]] <- as.character(length(res$body))
      res$body <- NULL
    }
    res
  }

  server <- httpuv::startServer(
    "127.0.0.1",
    httpuv::randomPort(),
    list(call = call)
  )
  writeLines(as.character(server$getPort()), paste0(port_path, ".tmp"))
  file.rename(paste0(port_path, ".tmp"), port_path)
  repeat {
    httpuv::service(1000)
  }
}
