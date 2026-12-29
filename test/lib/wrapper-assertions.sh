# shellcheck shell=bash
# Assertions shared by the SDKMAN wrapper's tests. Source it; don't run it.
#
# The sourcing script sets:
#   scratch    a directory for captured output
#   base_path  the PATH each bash under test starts with
#   home       the HOME each bash under test starts with (may change between scenarios; empty
#              leaves HOME unset)
# run_bash sets out, err, and status for it to read.
#
# The probes are single-quoted on purpose: they expand in the bash under test, not here.
# shellcheck disable=SC2016,SC2154,SC2034

failures=0

# The variables outside SDKMAN's own names (SDKMAN_*, sdkman_*, *_HOME, PATH) that SDKMAN's
# sdkman-init.sh, `sdk env install` (including a download), and `sdk env` assign or unset
# without declaring them local. The caller's own variables of these names must survive.
readonly sdkman_assigned_names=(
  bash_shell zsh_shell cygwin darwin solaris freebsd OLD_IFS scripts f candidate_name
  candidate_dir COMMAND QUALIFIER CMD_FOUND CMD_TARGET line VERSION VERSION_VALID CURRENT USE
  metadata_folder binary_input zip_output
)

# check DESCRIPTION EXPECTED ACTUAL
check() {
  if [ "$2" = "$3" ]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1"
    if [[ $2 == *$'\n'* || $3 == *$'\n'* ]]; then
      diff <(echo "$2") <(echo "$3") | sed 's/^/         /' || true
    else
      printf '         expected: %q\n         actual:   %q\n' "$2" "$3"
    fi
    failures=$((failures + 1))
  fi
}

# finish: print the summary and exit non-zero if any assertion failed
finish() {
  if [ "$failures" -gt 0 ]; then
    echo "$failures assertion(s) failed"
    exit 1
  fi
  echo "all assertions passed"
}

# run_bash BASH_ENV DIR [NAME=VALUE...] -- BASH_ARGS...
# Runs bash in DIR with only HOME, PATH, and the given variables in its environment. An empty
# BASH_ENV leaves it unset. DIR may be "deleted:PATH": bash then starts in PATH after PATH has
# been removed. Sets $out and $err to what it printed and $status to its exit status.
run_bash() {
  local bash_env=$1 dir=$2
  shift 2
  local -a env_vars=(PATH="$base_path")
  if [ -n "$home" ]; then env_vars+=(HOME="$home"); fi
  if [ -n "$bash_env" ]; then env_vars+=(BASH_ENV="$bash_env"); fi
  while [ "$1" != "--" ]; do
    env_vars+=("$1")
    shift
  done
  shift
  status=0
  case $dir in
    deleted:*)
      dir=${dir#deleted:}
      mkdir -p "$dir"
      (cd "$dir" && rmdir "$dir" && env -i "${env_vars[@]}" "$BASH" "$@") > "$scratch/out" 2> "$scratch/err" || status=$?
      ;;
    *)
      (cd "$dir" && env -i "${env_vars[@]}" "$BASH" "$@") > "$scratch/out" 2> "$scratch/err" || status=$?
      ;;
  esac
  out=$(< "$scratch/out")
  err=$(< "$scratch/err")
}

# probe TAG: the value the probe script printed on its "TAG:" line
probe() {
  sed -n "s/^$1://p" "$scratch/out"
}

# flag_state FLAGS LETTER: whether $- (FLAGS) has the option LETTER on
flag_state() {
  case $1 in
    *"$2"*) echo on ;;
    *) echo off ;;
  esac
}

# contains TEXT SUBSTRING: whether TEXT contains SUBSTRING
contains() {
  case $1 in
    *"$2"*) echo yes ;;
    *) echo no ;;
  esac
}

# trace_lines TEXT: how many lines of TEXT are xtrace output
trace_lines() {
  printf '%s\n' "$1" | grep -c '^+' || true
}

# Prints, one tagged line each, what the wrapper may and may not change in the caller. "leaks"
# names the wrapper's own variables and function, which must not outlive it.
readonly probe_script='
echo "pwd:$PWD"
echo "oldpwd:${OLDPWD-<unset>}"
echo "flags:$-"
echo "path:$PATH"
echo "java:$(command -v java)"
echo "java_home:${JAVA_HOME-<unset>}"
echo "sbt:$(command -v sbt)"
echo "sbt_home:${SBT_HOME-<unset>}"
leaks=""
for name in caller_flags caller_options caller_dir caller_oldpwd caller_oldpwd_state sdkmanrc_dir; do
  if [ -n "${!name+set}" ]; then leaks="$leaks $name"; fi
done
if declare -F __sdkman_init_wrapper > /dev/null; then leaks="$leaks __sdkman_init_wrapper()"; fi
echo "leaks:$leaks"
'

# check_caller_unchanged SCENARIO BASH_ENV DIR [NAME=VALUE...]
# The wrapper keeps the caller's stdout, options, directory, OLDPWD, variables, and namespace,
# and traces almost nothing of its own under bash -x.
check_caller_unchanged() {
  local scenario=$1 bash_env=$2 dir=$3
  shift 3

  run_bash "$bash_env" "$dir" "$@" -- -c 'echo hi'
  check "$scenario: \$(bash -c 'echo hi') is exactly hi" "hi" "$out"

  run_bash "$bash_env" "$dir" "$@" -- -c "$probe_script"
  check "$scenario: \$PWD is the directory bash started in" "$dir" "$(probe pwd)"
  check "$scenario: errexit stays off" off "$(flag_state "$(probe flags)" e)"
  check "$scenario: xtrace stays off" off "$(flag_state "$(probe flags)" x)"
  check "$scenario: none of the wrapper's variables or functions remain" "" "$(probe leaks)"

  local flags expected
  for flags in -e -x "-e -u -o pipefail"; do
    # shellcheck disable=SC2086 # $flags is several bash options
    run_bash "" "$dir" "$@" -- $flags -c 'set +o'
    expected=$out
    # shellcheck disable=SC2086
    run_bash "$bash_env" "$dir" "$@" -- $flags -c 'set +o'
    check "$scenario: bash $flags keeps exactly the options it started with" "$expected" "$out"
  done

  check_directory_kept "$scenario" "$bash_env" "$dir" "$@"
  check_variables_kept "$scenario" "$bash_env" "$dir" "$@"

  run_bash "" "$dir" "$@" -- -x -c 'echo hi'
  local own_trace_lines
  own_trace_lines=$(trace_lines "$err")
  run_bash "$bash_env" "$dir" "$@" -- -x -c 'echo hi'
  local wrapper_trace_lines=$(($(trace_lines "$err") - own_trace_lines))
  check "$scenario: bash -x shows fewer than 5 trace lines from the wrapper" yes \
    "$([ "$wrapper_trace_lines" -lt 5 ] && echo yes || echo "no: $wrapper_trace_lines")"
}

# check_directory_kept SCENARIO BASH_ENV DIR [NAME=VALUE...]
# The caller keeps the $PWD it started with (DIR, which may be a symlink, as the caller's logical
# path) and its $OLDPWD, including under set -o physical, and an unset $OLDPWD stays unset.
check_directory_kept() {
  local scenario=$1 bash_env=$2 dir=$3
  shift 3
  local flags expected
  for flags in "+o physical" "-o physical"; do
    # shellcheck disable=SC2086 # $flags is several bash options
    run_bash "" "$dir" PWD="$dir" OLDPWD="$scratch" "$@" -- $flags -c 'echo "$PWD $OLDPWD"'
    expected=$out
    # shellcheck disable=SC2086
    run_bash "$bash_env" "$dir" PWD="$dir" OLDPWD="$scratch" "$@" -- $flags -c 'echo "$PWD $OLDPWD"'
    check "$scenario: bash $flags keeps \$PWD and \$OLDPWD" "$expected" "$out"
  done
  run_bash "" "$dir" PWD="$dir" "$@" -- -c 'echo "${OLDPWD-<unset>}"'
  expected=$out
  run_bash "$bash_env" "$dir" PWD="$dir" "$@" -- -c 'echo "${OLDPWD-<unset>}"'
  check "$scenario: an unset \$OLDPWD stays unset" "$expected" "$out"

  # Bash marks OLDPWD exported at startup even when the environment has none, so a later cd
  # passes OLDPWD to the caller's children; an empty OLDPWD is set, not unset.
  local oldpwd_env
  for oldpwd_env in "" "OLDPWD="; do
    # shellcheck disable=SC2086 # an empty $oldpwd_env adds nothing
    run_bash "" "$dir" PWD="$dir" $oldpwd_env "$@" -- -c 'declare -p OLDPWD; cd /; env | grep "^OLDPWD=" || echo "no OLDPWD in the environment"'
    expected=$out
    # shellcheck disable=SC2086
    run_bash "$bash_env" "$dir" PWD="$dir" $oldpwd_env "$@" -- -c 'declare -p OLDPWD; cd /; env | grep "^OLDPWD=" || echo "no OLDPWD in the environment"'
    check "$scenario: ${oldpwd_env:-no} OLDPWD in the environment: OLDPWD keeps its value and export" \
      "$expected" "$out"
  done
}

# check_deleted_directory_kept SCENARIO BASH_ENV DIR [NAME=VALUE...]
# A caller whose working directory DIR was deleted stays there, rather than in $WORKSPACE.
check_deleted_directory_kept() {
  local scenario=$1 bash_env=$2 dir=$3
  shift 3
  local expected
  run_bash "" "deleted:$dir" PWD="$dir" "$@" -- -c 'echo "$PWD"; ls -a'
  expected=$out
  run_bash "$bash_env" "deleted:$dir" PWD="$dir" "$@" -- -c 'echo "$PWD"; ls -a'
  check "$scenario: a caller whose directory was deleted stays in it" "$expected" "$out"
}

# check_variables_kept SCENARIO BASH_ENV DIR [NAME=VALUE...]
# The caller's variables named like SDKMAN's globals keep their values and export, and the only
# new variables in the caller are SDKMAN's own (SDKMAN_*, sdkman_*, *_HOME) and bash's
# (BASH_ENV, which only the run with the wrapper has, and the ones bash sets after a pipeline or
# a regular expression match).
check_variables_kept() {
  local scenario=$1 bash_env=$2 dir=$3
  shift 3
  local -a sentinels=()
  local name expected
  for name in "${sdkman_assigned_names[@]}"; do sentinels+=("$name=caller's $name"); done

  run_bash "" "$dir" "${sentinels[@]}" "$@" -- -c "declare -p ${sdkman_assigned_names[*]}"
  expected=$out
  run_bash "$bash_env" "$dir" "${sentinels[@]}" "$@" -- -c "declare -p ${sdkman_assigned_names[*]}"
  check "$scenario: the caller's variables named like SDKMAN's globals are kept" "$expected" "$out"

  run_bash "" "$dir" "$@" -- -c 'compgen -v'
  printf '%s\n' "$out" | sort > "$scratch/variables-without-wrapper"
  run_bash "$bash_env" "$dir" "$@" -- -c 'compgen -v'
  printf '%s\n' "$out" | sort > "$scratch/variables-with-wrapper"
  check "$scenario: the only new variables are SDKMAN's own" "" \
    "$(comm -13 "$scratch/variables-without-wrapper" "$scratch/variables-with-wrapper" |
      grep -vE '^(SDKMAN_[A-Z_]+|sdkman_[a-z_]+|[A-Z]+_HOME|BASH_ENV|BASH_REMATCH|PIPESTATUS)$' | tr '\n' ' ' || true)"
  check "$scenario: no variable disappears" "" \
    "$(comm -23 "$scratch/variables-without-wrapper" "$scratch/variables-with-wrapper" | tr '\n' ' ')"
}

# check_without_home SCENARIO BASH_ENV DIR [NAME=VALUE...]
# With HOME unset, the wrapper doesn't stop bash -u or lose its options.
check_without_home() {
  local scenario=$1 bash_env=$2 dir=$3 saved_home=$home
  shift 3
  home=""
  run_bash "$bash_env" "$dir" "$@" -- -u -x -c "$probe_script"
  home=$saved_home
  check "$scenario: bash -u runs the caller's command" "0" "$status"
  check "$scenario: nounset stays on" on "$(flag_state "$(probe flags)" u)"
  check "$scenario: xtrace stays on" on "$(flag_state "$(probe flags)" x)"
  check "$scenario: none of the wrapper's variables or functions remain" "" "$(probe leaks)"
}

# check_pinned SCENARIO BASH_ENV DIR CANDIDATE=PINNED_HOME... -- [NAME=VALUE...]
# In the bash under test, and the next one, each candidate's pinned version is first on PATH
# and its <CANDIDATE>_HOME points at it.
check_pinned() {
  local scenario=$1 bash_env=$2 dir=$3
  shift 3
  local -a pins=()
  while [ "$1" != "--" ]; do
    pins+=("$1")
    shift
  done
  shift
  local shell pin candidate expected_home home_variable
  for shell in first second; do
    run_bash "$bash_env" "$dir" "$@" -- -c "$probe_script"
    for pin in "${pins[@]}"; do
      candidate=${pin%%=*}
      expected_home=${pin#*=}
      home_variable="$(echo "$candidate" | tr '[:lower:]' '[:upper:]')_HOME"
      check "$scenario, $shell shell: the pinned $candidate is first on PATH" \
        "$expected_home/bin/$candidate" "$(probe "$candidate")"
      check "$scenario, $shell shell: $home_variable is the pinned $candidate" \
        "$expected_home" "$(probe "${candidate}_home")"
    done
  done
}
