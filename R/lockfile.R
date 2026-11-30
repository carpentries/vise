#nocov start
renv_restore_args <- function(...) {
  args <- list(...)
  if ("retry" %in% names(formals(renv::restore)) && !"retry" %in% names(args)) {
    args$retry <- TRUE
  }
  args
}

renv_restore <- function(...) {
  do.call(renv::restore, renv_restore_args(...))
}

get_lockfile <- function(...) {
  if (packageVersion("renv") >= "1.0.0") {
    renv::lockfile_read(...)
  } else {
    asNamespace("renv")$lockfile(...)$data()
  }
}
#nocov enc
