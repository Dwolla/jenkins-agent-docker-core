#!/bin/bash
# SDKMAN initialization wrapper script
# This script is designed to be used as BASH_ENV to automatically configure
# SDKMAN when .sdkmanrc files are present in the workspace.
#
# When BASH_ENV is set to this script, it will be sourced by every non-interactive
# bash shell, ensuring SDKMAN is configured before any commands run.
#
# That includes every bash whose output a caller captures, such as `$(bash -c ...)` or a
# Makefile's `$(shell git rev-parse HEAD)` with SHELL=bash, so this script must never write to
# stdout: anything it printed would become part of the captured value. SDKMAN's output goes to
# stderr instead, where it still shows in the build log. For the same reason, it leaves the
# caller's shell as it found it apart from what SDKMAN sets up: its own SDKMAN_* and sdkman_*
# variables and functions, PATH, and each candidate's *_HOME. The caller keeps its shell options,
# its working directory and OLDPWD, and its own variables, including any that share a name with
# a variable SDKMAN assigns.

__sdkman_init_wrapper() {
  # Stop tracing first, silently, so a `bash -x` caller doesn't see every line of the wrapper
  { local caller_flags=$-; set +o xtrace; } 2> /dev/null
  local caller_options caller_dir caller_oldpwd caller_oldpwd_state sdkmanrc_dir=""
  caller_options=$(set +o)
  caller_dir=$PWD
  # Neither this function nor SDKMAN's initialization may stop the caller's shell
  set +o errexit +o nounset

  # Variables that sdkman-init.sh, `sdk env install` (including a download), and `sdk env` assign
  # or unset without declaring them local, apart from SDKMAN's own names. Declared local here, they
  # are SDKMAN's while it runs and disappear afterwards, and the caller's variables of the same
  # names are never touched.
  # shellcheck disable=SC2034 # SDKMAN, not this function, uses them
  local bash_shell zsh_shell cygwin darwin solaris freebsd OLD_IFS scripts f candidate_name \
    candidate_dir COMMAND QUALIFIER CMD_FOUND CMD_TARGET line VERSION VERSION_VALID CURRENT USE \
    metadata_folder binary_input zip_output

  if [ -f "$HOME/.sdkman/bin/sdkman-init.sh" ]; then
    {
      # shellcheck source=/dev/null
      source "$HOME/.sdkman/bin/sdkman-init.sh"

      # Check if .sdkmanrc exists in the current working directory or workspace
      # Jenkins workspace is typically in $WORKSPACE or current directory. Use the workspace's
      # only when the caller's directory still exists to come back to.
      if [ -f ".sdkmanrc" ]; then
        sdkmanrc_dir="."
      elif [ -n "${WORKSPACE:-}" ] && [ -f "${WORKSPACE}/.sdkmanrc" ] && [ -d "$caller_dir" ]; then
        sdkmanrc_dir="${WORKSPACE}"
      fi

      if [ -n "$sdkmanrc_dir" ]; then
        # The cd below changes OLDPWD, so note how to put it back. Bash marks OLDPWD exported at
        # startup even while it is unset, so that a later cd passes it to the caller's children.
        # declare -p shows that attribute on an unset OLDPWD in bash 5 and export -p in bash 3.2;
        # neither does in every case on its own.
        if [ -n "${OLDPWD+set}" ]; then
          caller_oldpwd_state="set"
          caller_oldpwd=$OLDPWD
        else
          case $'\n'"$(declare -p OLDPWD 2> /dev/null)"$'\n'"$(export -p)"$'\n' in
            *$'\n'"declare -x OLDPWD"$'\n'* | *$'\n'"export OLDPWD"$'\n'*) caller_oldpwd_state="exported-unset" ;;
            *) caller_oldpwd_state="unset" ;;
          esac
        fi
        # sdk env install and sdk env read .sdkmanrc from the current directory
        builtin cd "$sdkmanrc_dir" || true
        # Install the versions .sdkmanrc pins. This also points each candidate's home (JAVA_HOME)
        # at its pinned version and swaps an existing candidates/<candidate>/... entry on PATH
        # for the pinned one, but adds no entry: on a fresh agent PATH has no SDKMAN Java yet.
        sdk env install || true
        # With a default now in place, sdkman-init.sh adds current/bin for each candidate missing
        # from PATH; when the pin differs from the default, that includes the default's. sdk env
        # then swaps those entries for the pinned versions, so the pins come first on PATH.
        # shellcheck source=/dev/null
        source "$HOME/.sdkman/bin/sdkman-init.sh"
        # sdk env only uses what is installed, so it skips the SDKMAN service health check that
        # sdk env install already made; for this call only, since sdk reloads the config after.
        sdkman_healthcheck_enable=false sdk env || true
        builtin cd -L "$caller_dir" || true
        case $caller_oldpwd_state in
          set) OLDPWD=$caller_oldpwd ;;
          exported-unset)
            unset OLDPWD
            export OLDPWD
            ;;
          *) unset OLDPWD ;;
        esac
      fi
    } >&2
  fi

  # Bash turns errexit off inside the command substitution, so $(set +o) reports it off, and
  # xtrace was already off then: restore both from the caller's $-, xtrace last.
  eval "$caller_options"
  case $caller_flags in
    *e*) set -o errexit ;;
  esac
  case $caller_flags in
    *x*) set -o xtrace ;;
  esac
}

__sdkman_init_wrapper
unset -f __sdkman_init_wrapper
