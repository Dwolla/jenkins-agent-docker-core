#!/usr/bin/env bash
# Tests build/sdkman-init-wrapper.sh as BASH_ENV against a fake SDKMAN, without Docker.
#
# CI sets BASH_ENV to the wrapper, so every non-interactive bash sources it: scripts, `bash -c`,
# and command substitutions that start bash. The wrapper must put the Java that .sdkmanrc pins on
# PATH without writing to stdout, changing the caller's shell options or working directory, or
# leaving its own variables behind. test/sdkman-init-wrapper-e2e.sh checks the same against the
# real SDKMAN in the image.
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
readonly default_version=17.0.1-fake
readonly workspace="$scratch/workspace"
readonly workspace_subdir="$workspace/sub/dir"
readonly workspace_subdir_link="$scratch/link-to-subdir"
readonly broken_workspace="$scratch/broken-workspace"
readonly elsewhere="$scratch/elsewhere"

mkdir -p "$workspace_subdir" "$broken_workspace" "$elsewhere"
ln -s "$workspace_subdir" "$workspace_subdir_link"
echo "java=$pinned_version" > "$workspace/.sdkmanrc"
echo "java=unavailable" > "$broken_workspace/.sdkmanrc"

# Models SDKMAN 5.24's sdkman-init.sh, `sdk env install`, and `sdk env` (src/sdkman-env.sh,
# sdkman-use.sh, sdkman-install.sh, sdkman-path-helpers.sh) for java:
# - loading it reads variables that may be unset, so it fails under nounset
# - when candidates/java/current exists, loading it points JAVA_HOME at current, and puts
#   current/bin first on PATH unless PATH already mentions candidates/java/current
# - `sdk env install` installs the .sdkmanrc version without making it the default, then does
#   what `sdk env` does
# - `sdk env` does what `sdk use` does: it points JAVA_HOME at the .sdkmanrc version and swaps
#   the first candidates/java/<version> entry on PATH for it, but adds nothing to PATH when there
#   is no such entry; and if there is no current, it makes that version current
# - each `sdk` call first checks the SDKMAN service's health (recorded in ~/.sdkman/healthchecks)
#   unless sdkman_healthcheck_enable is false, then loads the config, which sets it back to true
# - loading it, `sdk`, and `sdk env install` assign globals the caller may have too: bash_shell,
#   f (unset afterwards), COMMAND, QUALIFIER, line, VERSION, and CURRENT
# Like SDKMAN, it writes its progress to stdout. Loading the fake also writes to stdout, to show
# the wrapper keeps that off stdout too.
cat > "$scratch/sdkman-init.sh" <<'EOF'
if [[ -z "$sdkman_fake_setting" ]]; then sdkman_fake_setting=default; fi
echo "fake sdkman-init loaded"
sdkman_healthcheck_enable=true
bash_shell=true
for f in "$HOME/.sdkman/bin"; do :; done
unset f
SDKMAN_CANDIDATES_DIR="$HOME/.sdkman/candidates"
if [[ -L "$SDKMAN_CANDIDATES_DIR/java/current" || -d "$SDKMAN_CANDIDATES_DIR/java/current" ]]; then
  export JAVA_HOME="$SDKMAN_CANDIDATES_DIR/java/current"
  echo "$PATH" | grep -q "$SDKMAN_CANDIDATES_DIR/java/current" ||
    PATH="$SDKMAN_CANDIDATES_DIR/java/current/bin:$PATH"
fi
export PATH

sdk() {
  COMMAND="$1"
  QUALIFIER="$2"
  if [[ "$sdkman_healthcheck_enable" != false ]]; then echo healthcheck >> "$HOME/.sdkman/healthchecks"; fi
  sdkman_healthcheck_enable=true
  case "$*" in
    "env install") __fake_sdk_env install ;;
    env) __fake_sdk_env use ;;
    *)
      echo "fake sdk supports only 'env install' and 'env', not: $*" >&2
      return 2
      ;;
  esac
}

__fake_sdk_env() {
  local version
  if [[ ! -f .sdkmanrc ]]; then
    echo "Could not find .sdkmanrc in the current directory."
    return 1
  fi
  while IFS= read -r line; do
    case $line in java=*) version=${line#java=} ;; esac
  done < .sdkmanrc
  if [[ $1 == install ]]; then
    VERSION=$version
    if [[ -d "$SDKMAN_CANDIDATES_DIR/java/$version" ]]; then
      echo "java $version is already installed."
    elif [[ $version == unavailable ]]; then
      echo "Stop! $version is not a valid java version."
    else
      CURRENT=""
      echo "Downloading: java $version"
      mkdir -p "$SDKMAN_CANDIDATES_DIR/java/$version/bin"
      printf '#!/bin/sh\necho "fake java %s"\n' "$version" > "$SDKMAN_CANDIDATES_DIR/java/$version/bin/java"
      chmod +x "$SDKMAN_CANDIDATES_DIR/java/$version/bin/java"
      echo "Installing: java $version"
    fi
  fi
  if [[ ! -d "$SDKMAN_CANDIDATES_DIR/java/$version" ]]; then
    echo "Stop! java $version is not installed."
    return 1
  fi
  export JAVA_HOME="$SDKMAN_CANDIDATES_DIR/java/$version"
  if [[ $PATH =~ ${SDKMAN_CANDIDATES_DIR}/java/([^/:]+) ]]; then
    local matched_version=${BASH_REMATCH[1]}
    export PATH=${PATH//${SDKMAN_CANDIDATES_DIR}\/java\/${matched_version}/${SDKMAN_CANDIDATES_DIR}\/java\/${version}}
  fi
  if [[ ! (-L "$SDKMAN_CANDIDATES_DIR/java/current" || -d "$SDKMAN_CANDIDATES_DIR/java/current") ]]; then
    echo "Setting java version $version as default."
    ln -s "$version" "$SDKMAN_CANDIDATES_DIR/java/current"
  fi
  echo "Using java version $version in this shell."
}
EOF

# use_fake_home NAME DEFAULT_VERSION INSTALLED_VERSION...
# Points $home at a new fake HOME with SDKMAN and fake Javas installed. An empty DEFAULT_VERSION
# means no default (no candidates/java/current), as on a fresh agent.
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

use_fake_home fresh-agent ""
check_pinned "fresh agent (no default Java)" "$wrapper" "$workspace" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"
check "fresh agent (no default Java): two shells check SDKMAN's health once each" 2 \
  "$(wc -l < "$home/.sdkman/healthchecks" | tr -d ' ')"

use_fake_home default-differs "$default_version" "$default_version"
check_pinned "the default Java differs from the pin" "$wrapper" "$workspace" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"

use_fake_home default-is-pin "$pinned_version" "$pinned_version"
check_pinned "the default Java is the pin" "$wrapper" "$workspace" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"

use_fake_home pin-in-cwd "$default_version" "$default_version" "$pinned_version"
check_caller_unchanged ".sdkmanrc in the current directory" "$wrapper" "$workspace" WORKSPACE="$workspace"

use_fake_home pin-in-workspace "$default_version" "$default_version" "$pinned_version"
check_caller_unchanged ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" WORKSPACE="$workspace"
check_pinned ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$workspace_subdir" \
  "java=$home/.sdkman/candidates/java/$pinned_version" -- WORKSPACE="$workspace"
check_directory_kept "started in a symlink to a subdirectory of \$WORKSPACE" "$wrapper" \
  "$workspace_subdir_link" WORKSPACE="$workspace"
check_deleted_directory_kept ".sdkmanrc only in \$WORKSPACE" "$wrapper" "$scratch/deleted" WORKSPACE="$workspace"
check_without_home "HOME unset" "$wrapper" "$workspace" WORKSPACE="$workspace"

use_fake_home bash-u "$default_version" "$default_version" "$pinned_version"
run_bash "$wrapper" "$workspace" WORKSPACE="$workspace" -- -u -c "$probe_script"
check "bash -u: the pinned Java is first on PATH" "$home/.sdkman/candidates/java/$pinned_version/bin/java" "$(probe java)"

scenario="no .sdkmanrc anywhere"
use_fake_home no-sdkmanrc "$default_version" "$default_version"
check_caller_unchanged "$scenario" "$wrapper" "$elsewhere"
run_bash "$wrapper" "$elsewhere" -- -c 'echo hi'
check "$scenario: nothing but SDKMAN's own init output on stderr" "fake sdkman-init loaded" "$err"
run_bash "$wrapper" "$elsewhere" -- -c "$probe_script"
check "$scenario: PATH gains only SDKMAN's default Java" \
  "$home/.sdkman/candidates/java/current/bin:$base_path" "$(probe path)"
check "$scenario: JAVA_HOME is SDKMAN's default Java" "$home/.sdkman/candidates/java/current" "$(probe java_home)"

scenario="sdk env install fails"
use_fake_home install-fails "$default_version" "$default_version"
run_bash "$wrapper" "$broken_workspace" WORKSPACE="$broken_workspace" -- -e -c 'echo hi'
check "$scenario: bash -e still runs the caller's command and exits 0" "0 hi" "$status $out"
check "$scenario: SDKMAN's error goes to stderr" yes "$(contains "$err" "unavailable is not a valid java version")"

finish
