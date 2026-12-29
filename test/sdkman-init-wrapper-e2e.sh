#!/usr/bin/env bash
# Tests the wrapper the image installs as BASH_ENV against the real SDKMAN in that image.
#
# It needs no network: the container runs with --network none, and each scenario lays out
# SDKMAN's candidates by hand, with small scripts standing in for each version's bin/java or
# bin/sbt. SDKMAN treats a version whose directory exists as installed, so `sdk env install`
# leaves the same state it leaves after a download.
#
# The image installs whatever SDKMAN is current when it is built, so this also catches a newer
# SDKMAN that assigns a global the wrapper doesn't yet keep from the caller, on the paths it runs
# here: sdkman-init.sh, `sdk env install` of an installed version, and `sdk env`. Offline, SDKMAN
# never reaches its version check, download, checksum, or post-install code, so a new global
# there would go unnoticed.
#
# Usage: test/sdkman-init-wrapper-e2e.sh IMAGE
# (`make e2e` builds the image and runs this.) Inside the container it runs itself with --inside.
# Prints one ok/FAIL line per assertion and exits non-zero if any fail.

set -o errexit -o nounset -o pipefail

if [ "${1:-}" != "--inside" ]; then
  if [ $# -ne 1 ]; then
    echo "usage: $0 IMAGE" >&2
    exit 2
  fi
  test_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
  exec docker run --rm --network none --volume "$test_dir:/test:ro" --entrypoint bash "$1" \
    /test/sdkman-init-wrapper-e2e.sh --inside
fi

readonly wrapper=/usr/local/bin/sdkman-init-wrapper.sh
base_path=$PATH
home=$HOME
# shellcheck source=test/lib/wrapper-assertions.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/wrapper-assertions.sh"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
readonly scratch

readonly candidates="$HOME/.sdkman/candidates"
readonly pinned_java=21.0.5-fake
readonly default_java=17.0.1-fake
readonly pinned_sbt=1.10.0-fake
readonly default_sbt=1.9.0-fake
readonly workspace="$scratch/workspace"
readonly workspace_subdir="$workspace/sub/dir"
readonly workspace_subdir_link="$scratch/link-to-subdir"
readonly sbt_workspace="$scratch/sbt-workspace"
readonly broken_workspace="$scratch/broken-workspace"
readonly elsewhere="$scratch/elsewhere"

mkdir -p "$workspace_subdir" "$sbt_workspace" "$broken_workspace" "$elsewhere"
ln -s "$workspace_subdir" "$workspace_subdir_link"
echo "java=$pinned_java" > "$workspace/.sdkmanrc"
printf 'java=%s\nsbt=%s\n' "$pinned_java" "$pinned_sbt" > "$sbt_workspace/.sdkmanrc"
echo "java=99.0.0-unavailable" > "$broken_workspace/.sdkmanrc"

# install CANDIDATE DEFAULT_VERSION INSTALLED_VERSION...
# Installs stand-ins for these versions of CANDIDATE, replacing any others. An empty
# DEFAULT_VERSION means no default (no candidates/CANDIDATE/current), as on a fresh agent.
install() {
  local candidate=$1 default=$2 version
  shift 2
  rm -rf "${candidates:?}/$candidate"
  mkdir -p "$candidates/$candidate"
  for version in "$@"; do
    mkdir -p "$candidates/$candidate/$version/bin"
    printf '#!/bin/sh\necho "stand-in %s %s"\n' "$candidate" "$version" > "$candidates/$candidate/$version/bin/$candidate"
    chmod +x "$candidates/$candidate/$version/bin/$candidate"
  done
  if [ -n "$default" ]; then ln -s "$default" "$candidates/$candidate/current"; fi
}

install java "" "$pinned_java"
check_pinned "fresh agent (no default Java)" "$wrapper" "$workspace" \
  "java=$candidates/java/$pinned_java" -- WORKSPACE="$workspace"

install java "$default_java" "$default_java" "$pinned_java"
check_pinned "the default Java differs from the pin" "$wrapper" "$workspace" \
  "java=$candidates/java/$pinned_java" -- WORKSPACE="$workspace"

install java "$pinned_java" "$pinned_java"
check_pinned "the default Java is the pin" "$wrapper" "$workspace" \
  "java=$candidates/java/$pinned_java" -- WORKSPACE="$workspace"

install java "" "$pinned_java"
install sbt "" "$pinned_sbt"
check_pinned "java and sbt, fresh agent (no defaults)" "$wrapper" "$sbt_workspace" \
  "java=$candidates/java/$pinned_java" "sbt=$candidates/sbt/$pinned_sbt" -- WORKSPACE="$sbt_workspace"

install java "$default_java" "$default_java" "$pinned_java"
install sbt "$default_sbt" "$default_sbt" "$pinned_sbt"
check_pinned "java and sbt, defaults differ from the pins" "$wrapper" "$sbt_workspace" \
  "java=$candidates/java/$pinned_java" "sbt=$candidates/sbt/$pinned_sbt" -- WORKSPACE="$sbt_workspace"
install sbt ""

install java "$default_java" "$default_java" "$pinned_java"
check_caller_unchanged ".sdkmanrc in the current directory" "$wrapper" "$workspace" WORKSPACE="$workspace"
check_caller_unchanged ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" WORKSPACE="$workspace"
check_pinned ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" \
  "java=$candidates/java/$pinned_java" -- WORKSPACE="$workspace"
check_directory_kept "started in a symlink to a subdirectory of \$WORKSPACE" "$wrapper" \
  "$workspace_subdir_link" WORKSPACE="$workspace"
check_deleted_directory_kept ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$scratch/deleted" WORKSPACE="$workspace"
check_without_home "HOME unset" "$wrapper" "$workspace" WORKSPACE="$workspace"
check_caller_unchanged "no .sdkmanrc anywhere" "$wrapper" "$elsewhere"

run_bash "$wrapper" "$workspace" WORKSPACE="$workspace" -- -u -c "$probe_script"
check "bash -u: the pinned Java is first on PATH" "$candidates/java/$pinned_java/bin/java" "$(probe java)"

# A stand-in curl records each request SDKMAN makes and fails as an unreachable network would.
mkdir -p "$scratch/curl"
printf '#!/bin/sh\necho "$*" >> %s/curl.log\nexit 7\n' "$scratch" > "$scratch/curl/curl"
chmod +x "$scratch/curl/curl"
base_path="$scratch/curl:$PATH"
run_bash "$wrapper" "$workspace" WORKSPACE="$workspace" -- -c 'true'
base_path=$PATH
check "one shell checks SDKMAN's health once" 1 "$(grep -c '/healthcheck' "$scratch/curl.log" || true)"

scenario="sdk env install fails"
run_bash "$wrapper" "$broken_workspace" WORKSPACE="$broken_workspace" -- -e -c 'echo hi'
check "$scenario: bash -e still runs the caller's command and exits 0" "0 hi" "$status $out"
check "$scenario: SDKMAN's error goes to stderr" yes "$(contains "$err" "99.0.0-unavailable")"

finish
