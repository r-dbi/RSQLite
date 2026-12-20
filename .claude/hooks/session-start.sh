#!/bin/bash
# Provision the toolchain a Claude Code cloud session needs to build and test RSQLite.
# AGENTS.md says what this installs and which commands it enables.
set -euo pipefail

# A laptop already has its own R; only the cloud container starts empty.
if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

cd "${CLAUDE_PROJECT_DIR:-.}"

export DEBIAN_FRONTEND=noninteractive

# R itself, from CRAN's repository for the container's Ubuntu release, which
# carries a newer R than Ubuntu's own and matches the binaries used below.
if ! command -v Rscript >/dev/null; then
  . /etc/os-release
  curl -fsSL https://cloud.r-project.org/bin/linux/ubuntu/marutter_pubkey.asc \
    -o /etc/apt/trusted.gpg.d/cran_ubuntu_key.asc
  echo "deb https://cloud.r-project.org/bin/linux/ubuntu ${VERSION_CODENAME}-cran40/" \
    > /etc/apt/sources.list.d/cran.list
  apt-get update -qq
  apt-get install -y --no-install-recommends r-base-dev
fi

# System libraries: libcurl enables the optional HTTP VFS that DESCRIPTION
# names, libxml2 and libssl build the packages under Suggests that need them.
for pkg in libcurl4-openssl-dev libxml2-dev libssl-dev; do
  dpkg -s "$pkg" >/dev/null 2>&1 || { apt-get update -qq; apt-get install -y --no-install-recommends "$pkg"; }
done

# Dependencies land in R's site library, outside the checkout, so the record of
# what they were installed from lives there too: a container rebuilt without
# them must install again even when the checkout is untouched.
hashes="$(Rscript -e 'cat(.libPaths()[1])')/.session-start.sha256"
if ! sha256sum --check --status "$hashes" 2>/dev/null; then
  rm -f "$hashes"

  # Binaries for this Ubuntu release, so a dependency tree that would otherwise
  # compile for several minutes installs in seconds.
  . /etc/os-release
  Rscript -e "options(repos = c(P3M = sprintf('https://p3m.dev/cran/__linux__/%s/latest', '${VERSION_CODENAME}'), CRAN = 'https://cloud.r-project.org')); \
    if (!requireNamespace('pak', quietly = TRUE)) install.packages('pak'); \
    pak::local_install_deps(dependencies = TRUE)"

  sha256sum .claude/hooks/session-start.sh DESCRIPTION > "$hashes" || rm -f "$hashes"
fi
