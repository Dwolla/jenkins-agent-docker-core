#!/usr/bin/env bash
# Tests build/sdkman-init-wrapper.sh as BASH_ENV against a fake SDKMAN, without Docker.
#
# CI sets BASH_ENV to the wrapper, so every non-interactive bash sources it: scripts, `bash -c`,
# and command substitutions that start bash. The wrapper must put the Java that .sdkmanrc pins on
# PATH without writing to stdout, changing the caller's shell options or working directory, or
# leaving its own variables behind.
#
# Usage: test/sdkman-init-wrapper-test.sh
# Prints one ok/FAIL line per assertion and exits non-zero if any fail.

set -o errexit -o nounset -o pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
readonly wrapper="$repo_root/build/sdkman-init-wrapper.sh"
readonly base_path=/usr/bin:/bin
# shellcheck source=test/lib/wrapper-assertions.sh
source "$repo_root/test/lib/wrapper-assertions.sh"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# The physical path, because the bash under test reports $PWD without symlinks (macOS's /var)
scratch=$(cd "$scratch" && pwd -P)
readonly scratch

readonly pinned_version=21.0.5-fake
readonly workspace="$scratch/workspace"
readonly workspace_subdir="$workspace/sub/dir"
readonly workspace_subdir_link="$scratch/link-to-subdir"
readonly broken_workspace="$scratch/broken-workspace"
readonly elsewhere="$scratch/elsewhere"

mkdir -p "$workspace_subdir" "$broken_workspace" "$elsewhere"
ln -s "$workspace_subdir" "$workspace_subdir_link"
echo "java=$pinned_version" > "$workspace/.sdkmanrc"
echo "java=unavailable" > "$broken_workspace/.sdkmanrc"

# Like SDKMAN:
# - loading it reads variables that may be unset, so it fails under nounset
# - `sdk env install` reads ./.sdkmanrc, writes its progress to stdout, and puts the pinned Java
#   on PATH
# - loading it, `sdk`, and `sdk env install` assign globals the caller may have too: bash_shell,
#   f (unset afterwards), COMMAND, QUALIFIER, line, VERSION, and CURRENT
# Loading the fake also writes to stdout, to show the wrapper keeps that off stdout too.
cat > "$scratch/sdkman-init.sh" <<'EOF'
if [[ -z "$sdkman_fake_setting" ]]; then sdkman_fake_setting=default; fi
echo "fake sdkman-init loaded"
bash_shell=true
for f in "$HOME/.sdkman/bin"; do :; done
unset f
sdk() {
  local version
  COMMAND="$1"
  QUALIFIER="$2"
  if [ "$*" != "env install" ]; then
    echo "fake sdk supports only 'env install', not: $*" >&2
    return 2
  fi
  if [ ! -f .sdkmanrc ]; then
    echo "Could not find .sdkmanrc in the current directory."
    return 1
  fi
  while IFS= read -r line; do
    case $line in java=*) version=${line#java=} ;; esac
  done < .sdkmanrc
  VERSION=$version
  if [ ! -d "$HOME/.sdkman/candidates/java/$version" ]; then
    CURRENT=""
    echo "Stop! $version is not a valid java version."
    return 1
  fi
  echo "Downloading: java $version"
  export JAVA_HOME="$HOME/.sdkman/candidates/java/$version"
  export PATH="$JAVA_HOME/bin:$PATH"
  echo "Using java version $version in this shell."
}
EOF

# use_fake_home NAME DEFAULT_VERSION INSTALLED_VERSION...
# Points $home at a new fake HOME with SDKMAN and fake Javas installed. An empty DEFAULT_VERSION
# means no default (no candidates/java/current).
use_fake_home() {
  local name=$1 default=$2 version
  shift 2
  home="$scratch/homes/$name"
  mkdir -p "$home/.sdkman/bin" "$home/.sdkman/candidates/java"
  cp "$scratch/sdkman-init.sh" "$home/.sdkman/bin/sdkman-init.sh"
  for version in "$@"; do
    mkdir -p "$home/.sdkman/candidates/java/$version/bin"
    printf '#!/bin/sh\necho "fake java %s"\n' "$version" > "$home/.sdkman/candidates/java/$version/bin/java"
    chmod +x "$home/.sdkman/candidates/java/$version/bin/java"
  done
  if [ -n "$default" ]; then ln -s "$default" "$home/.sdkman/candidates/java/current"; fi
}

use_fake_home pinned-java-installed "" "$pinned_version"

check_caller_unchanged ".sdkmanrc in the current directory" "$wrapper" "$workspace" WORKSPACE="$workspace"
check_pinned ".sdkmanrc in the current directory" "$wrapper" "$workspace" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"

check_caller_unchanged ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" WORKSPACE="$workspace"
check_pinned ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"
check_directory_kept "started in a symlink to a subdirectory of \$WORKSPACE" "$wrapper" \
  "$workspace_subdir_link" WORKSPACE="$workspace"
check_deleted_directory_kept ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$scratch/deleted" WORKSPACE="$workspace"
check_without_home "HOME unset" "$wrapper" "$workspace" WORKSPACE="$workspace"

run_bash "$wrapper" "$workspace" WORKSPACE="$workspace" -- -u -c "$probe_script"
check "bash -u: the pinned Java is first on PATH" "$home/.sdkman/candidates/java/$pinned_version/bin/java" "$(probe java)"

scenario="no .sdkmanrc anywhere"
check_caller_unchanged "$scenario" "$wrapper" "$elsewhere"
run_bash "$wrapper" "$elsewhere" -- -c 'echo hi'
check "$scenario: nothing but SDKMAN's own init output on stderr" "fake sdkman-init loaded" "$err"
run_bash "$wrapper" "$elsewhere" -- -c "$probe_script"
check "$scenario: PATH is unchanged" "$base_path" "$(probe path)"
check "$scenario: JAVA_HOME stays unset" "<unset>" "$(probe java_home)"

scenario="sdk env install fails"
run_bash "$wrapper" "$broken_workspace" WORKSPACE="$broken_workspace" -- -e -c 'echo hi'
check "$scenario: bash -e still runs the caller's command and exits 0" "0 hi" "$status $out"
check "$scenario: SDKMAN's error goes to stderr" yes "$(contains "$err" "unavailable is not a valid java version")"

finish
