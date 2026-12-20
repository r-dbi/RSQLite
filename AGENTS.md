# AGENTS.md

Orienting doc for an AI coding agent working on RSQLite.
Format: [agents.md](https://agents.md/).

## What shapes the setup

RSQLite embeds the SQLite engine and links it statically, and `DESCRIPTION` states that system libraries are never consulted.
So building and testing this package reaches no database server, no driver manager, and no network,
and a sandbox that cannot open a database port runs the whole suite all the same.
The optional HTTP virtual file system is the one part that talks to a network, and only when libcurl was present at build time.

## Software this package needs

A Claude Code cloud session starts without R.
[`.claude/hooks/session-start.sh`](.claude/hooks/session-start.sh) installs what the package needs, and
[`.claude/settings.json`](.claude/settings.json) registers it to run at every session start, resume, clear and compact:

- R, from CRAN's repository for the container's Ubuntu release, which carries a newer R than Ubuntu's own.
- The system libraries the packages under `Suggests` build against, libcurl among them, so that the HTTP VFS is compiled in.
- The dependency tree `DESCRIPTION` declares, as binaries for that Ubuntu release,
  which installs in seconds where source would take minutes.

The hook does nothing on a laptop, where `CLAUDE_CODE_REMOTE` is unset and R is already installed.
It installs only when its own text or `DESCRIPTION` has changed since the last install that succeeded,
recording that in the R library it fills, so a container rebuilt without the library installs again even on an untouched checkout.
Verified on 2026-12-20 in one container: 2m49s on the first run, 0.17s on a run with nothing to do.

## Working on it

Run these from the package root.

- Compile and install the package: `R CMD INSTALL --no-docs --no-multiarch .`, which took 1m19s on that container.
  The C sources are rebuilt from scratch whenever they change, so expect that cost after touching `src/`.
- Run one test file: `Rscript -e 'testthat::test_local(filter = "dbConnect")'`, where the filter is a test file's name without its prefix.
  A filter that matches no file fails with "No test files found" rather than running nothing quietly.
- Run the suite: `Rscript -e 'testthat::test_local()'`.
- Reinstall before testing a change to `src/` or `R/`, since `test_local` loads the installed package.

## Two limits of a cloud session

- A cloud session's GitHub access covers only the repositories attached to it,
  so install an R package from CRAN or from a binary mirror, never from a GitHub reference.
- The formatter this repository's CI applies is not on CRAN, and that is the reason this page names no local formatting command.
  Leave formatting to the style job on the pull request, which posts its changes as suggestions.
