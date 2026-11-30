ci_parse_snapshot_report_packages <- function(snapshot_report) {
  header <- which(startsWith(trimws(snapshot_report), "#"))
  if (length(header)) {
    header <- seq(min(header) - 1L)
  }
  footer <- tryCatch(seq(which(startsWith(trimws(snapshot_report), "- Lockfile")),
  length(snapshot_report)), error = function(e) length(snapshot_report))
  snapshot_report_clean <- snapshot_report[-c(header, footer)]
  return(snapshot_report_clean)
}

ci_parse_install_report_packages <- function(install_report) {
  header <- which(startsWith(trimws(install_report), "The following package(s) will be installed:"))
  if (length(header)) {
    header <- seq(min(header) - 1L)
  }
  footer <- tryCatch(seq(which(startsWith(trimws(install_report), "These packages will be installed into")),
  length(install_report)), error = function(e) length(install_report))
  install_report_clean <- install_report[-c(header, footer)]
  return(install_report_clean)
}

ci_should_skip_final_restore <- function(restore_env) {
  isTRUE(restore_env$skip_final_restore) ||
    (!is.null(restore_env$n) && is.numeric(restore_env$n) && length(restore_env$n) == 1L && restore_env$n > 0)
}

ci_package_update_check <- function(lib, lockfile) {
  report_env = new.env()

  cat("::group::CI Package Update Check\n")
  updates <- renv::update(library = lib, check = TRUE)
  updates_needed <- !identical(updates, TRUE)

  report_env$n <- 0
  report_env$report <- character(0)

  if (updates_needed) {
    # apply the updates and run a snapshot if the dry run found updates
    renv::update(library = lib)

    # The update report has some noise from the snapshot, so we need to clean
    # it up by removing the header (that starts before the `# CRAN` signifier)
    # and the footer that starts with ` - Lockfile written to`
    snapshot_report <- ci_parse_snapshot_report_packages(
      utils::capture.output(renv::snapshot(lockfile = lockfile, library = lib, prompt = FALSE, force = TRUE))
    )

    # We can detect the number of updated packages via checking the number of
    # ticks the output has. This is crude, but the updates from
    # renv::update(check = TRUE) no longer gives us an accurate count because
    # it also counts packages that were accidentally inserted.
    n_updates <- sum(startsWith(trimws(snapshot_report), "-"))
    report_env$n <- report_env$n + n_updates
    report_env$report <- c(report_env$report, snapshot_report)
    cat("Updating", n_updates, "packages", "\n")
    cat("::endgroup::\n")
  }

  invisible(report_env)
}

#' Update Packages in a {renv} lockfile in GitHub Actions
#'
#' With actively developed projects, it can be beneficial to auto-update
#' packages used in the project with a failsafe to roll back versions in case
#' there are breaking changes that need to be fixed. This is normally
#' accomplished via the function [renv::update()], but that assumes that no new
#' packages have been introduced into your workflow. This function searches for
#' new packages, and updates existing packages.
#'
#' @param profile the profile of the renv project
#' @param update a character vector of `'true'` (default) or `'false'`, which
#'   indicates whether or not the existing packages should be updated.
#' @param force_renv_init a character vector of `'true'` or `'false'` (default), to
#'   force the re-initialization of renv even if a lockfile exists.
#'   This can be useful if you want to ensure that Bioconductor
#'   packages are properly initialized. This can also be useful to update
#'   broken or very old packages, or when R updates and existing package versions
#'   cannot be restored.
#' @param repos the repositories to use in the search.
#' @export
ci_update <- function(profile = 'lesson-requirements', update = 'true', force_renv_init = 'false', repos = NULL) {
  Sys.setenv("RENV_PROFILE" = profile)
  lib  <- renv::paths$library()
  lock <- renv::paths$lockfile()
  current_lock <- get_lockfile(lock)
  on_linux <- Sys.info()[["sysname"]] == "Linux"
  if (!is.null(repos))
    options(repos = repos)

  renv::load()

  n <- 0
  the_report <- character(0)
  skip_final_restore <- TRUE

  should_force_renv_init <- as.logical(toupper(force_renv_init))
  should_update <- as.logical(toupper(update))
  if (should_force_renv_init) {
    cat("Forcing renv initialisation at user request\n")

    uses_bioc <- current_lock$Bioconductor
    if (!is.null(uses_bioc)) {
      renv::init(bioconductor = TRUE, profile = profile)
    }

    if (should_update) {
      cat("Forcing package restore check\n")
      updated <- tryCatch({
        restore_output <- utils::capture.output(
          renv_restore(library = lib, lockfile = lock, prompt = FALSE, rebuild = FALSE),
          type = "message"
        )
        restore_env <- new.env()
        restore_env$n <- 0
        restore_env$report <- restore_output
        restore_env
      }, error = function(e) {
        cat("Restore failed:", conditionMessage(e), "\n")
        failmsg <- strsplit(sub("failed to install ", "", conditionMessage(e)), ",")
        restore_env <- new.env()
        restore_env$n <- 0
        restore_env$report <- failmsg
        restore_env$skip_final_restore <- FALSE

        if (length(failmsg) > 0) {
          failed_restore_output <- gsub("\"", "", trimws(failmsg[[1]]))
          n_failed_restore <- length(failed_restore_output)

          failed_report <- paste0("The following ", n_failed_restore, " packages failed to restore:\n\n")
          failed_report <- paste0(failed_report, paste(failed_restore_output, collapse = "\n"), "\n\n", "Attempting to update these packages to the latest CRAN versions.\n\n")

          cat("::group::Attempting repair by updating", n_failed_restore, "packages to latest CRAN versions\n")

          # Use CRAN instead of lockfile RSPM snapshots, preferring binaries
          options(repos = c(CRAN = "https://cloud.r-project.org", RSPM = Sys.getenv("RSPM")))
          options(pkgType = "binary")

          pkgs <- names(current_lock$Packages)

          cat("Updating", length(pkgs), "packages from current CRAN\n")
          install_result <- tryCatch({
            ci_parse_install_report_packages(
              utils::capture.output(renv::install(pkgs, library = lib, prompt = FALSE, rebuild = FALSE, type = "binary"))
            )
          }, error = function(e2) {
            cat("Binary install failed, trying with source allowed:\n")
            cat(conditionMessage(e2), "\n")
            ci_parse_install_report_packages(
              utils::capture.output(renv::install(pkgs, library = lib, prompt = FALSE, rebuild = TRUE))
            )
          })
          n_installed <- sum(startsWith(trimws(install_result), "-"))
          cat("::endgroup::\n")

          cat("::group::Updating lockfile\n")
          snapshot_report <- ci_parse_snapshot_report_packages(
            utils::capture.output(renv::snapshot(lockfile = lock, library = lib, prompt = FALSE, force = TRUE))
          )
          cat("::endgroup::\n")

          failed_report <- paste0(failed_report, paste0("Repaired ", n_installed, " packages successfully.\n"))

          restore_env$n <- n_installed
          restore_env$report <- c(failed_report, install_result, snapshot_report)
          restore_env$skip_final_restore <- TRUE

          cat("Repaired", restore_env$n, "packages\n")
        }
        restore_env
      })
      n <- n + updated$n
      skip_final_restore <- ci_should_skip_final_restore(updated)
      the_report <- c(the_report, updated$report)
    }
  }

  # Detect any new packages that entered the lesson --------------------
  cat("::group::Discovering new packages\n")
  tryCatch({
      options(repos = repos)
      options(pkgType = "binary")
      hydra <- renv::hydrate(library = lib, update = TRUE)
    },
    error = function(e) {
      cat("There was an error... trying again\n")
      cat(e$message)
    }
  )
  # if there are errors here, it might be because we did not account for them
  # when enumerating the system requirements. This accounts for that by
  # attempting the sysreqs installation and then re-trying the hydration
  if (!exists("hydra") || is.null(hydra)) {
    cat("No hydration output detected. There might be errors ahead ...\n")
    skip_final_restore <- FALSE
  } else {
    if (length(hydra$missing) && on_linux) {
      cat("Some packages failed installation... attempting to find system requirements\n")
      ci_new_pkgs_sysreqs(hydra$missing)
      hydra <- renv::hydrate(library = lib, update = TRUE)

      if (exists("hydra") && !is.null(hydra) && length(hydra$missing)) {
        pkgs_to_install <- vapply(hydra$missing, function(pkg) pkg$package, character(1))
        for (pkg_name in pkgs_to_install) {
          pkg_info <- current_lock$Packages[[pkg_name]]

          if (!is.null(pkg_info$Source) && pkg_info$Source == "GitHub") {
            cat("Trying GitHub for:", paste(pkg_name, collapse = ", "), "\n")
            ref <- sprintf("%s/%s", pkg_info$RemoteUsername, pkg_info$RemoteRepo)
            renv::install(ref, library = lib)
          }
        }
        skip_final_restore <- FALSE
      }
    }
  }

  if (skip_final_restore) {
    rest <- NULL
  } else {
    cat("::group::Issues detected! Attempting final package library restore...\n")
    rest <- renv_restore(library = lib, lockfile = lock)
  }
  cat("::endgroup::\n")

  # The first snapshot captures the packages that were added during hydrate and
  # it will also capture the packages that were removed in the process
  snap_report <- utils::capture.output(new_lock <- renv::snapshot(library = lib, lockfile = lock, force = TRUE))
  snap_report <- snap_report[startsWith(trimws(snap_report), "-")]

  sneaky_pkgs <- setdiff(names(new_lock$Packages), names(current_lock$Packages))
  have_new_pkgs <- length(sneaky_pkgs)
  removed_some_pkgs <- length(head(snap_report, -1L))
  changes <- vapply(union(names(current_lock$Packages), names(new_lock$Packages)), function(pkg) {
    old <- current_lock$Packages[[pkg]]
    new <- new_lock$Packages[[pkg]]
    if (is.null(old) || is.null(new)) {
      return(TRUE)
    }
    !identical(old$Version, new$Version)
  }, logical(1))

  # When we are on linux, we have to make sure to install the system
  # requirements for any new packages that come along
  if (on_linux && have_new_pkgs) {
    ci_sysreqs(lock, execute = TRUE)
  }

  #if (have_new_pkgs || removed_some_pkgs) {
  if (length(changes) > 0) {
    changelist <- names(changes)[changes]
    n <- n + length(changelist)
    the_report <- c(the_report,
      "# UPDATED, NEW, OR REMOVED PACKAGES -------------------------------",
      head(snap_report, -1L), # to get rid of lockfile report
      ""
    )
    cat(n, "packages found", paste(changelist, collapse = ", "), "\n")
  }
  cat("::endgroup::\n")

  # Check for updates to packages --------------------------------------
  if (should_update) {
    update_report <- ci_package_update_check(lib, lock)
    the_report <- c(the_report, update_report$report)
    n <- n + update_report$n
  }

  cat("::group::Cleaning the cache\n")
  renv::clean(actions = c('package.locks', 'library.tempdirs', 'unused.packages'))
  cat("::endgroup::\n")
  # Construct the output -----------------------------------------------
  cat("::group::Creating the output\n")
  meow("report", the_report)
  meow("n", n)
  meow("date", as.character(Sys.Date()))
  cat("::endgroup::\n")
}
