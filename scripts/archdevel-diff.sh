#!/usr/bin/env bash
set -euo pipefail

ARCHDEVEL_BIN="${ARCHDEVEL_BIN:-archdevel}"

colorize_diff() {
    awk '
        BEGIN {
            reset = "\033[0m"
            bold = "\033[1m"
            dim = "\033[2m"
            red = "\033[31m"
            green = "\033[32m"
            yellow = "\033[33m"
            cyan = "\033[36m"
            bold_cyan = "\033[1;36m"
        }
        /^archdevel diff / { print bold $0 reset; next }
        /^\[.*\]$/ { print bold_cyan $0 reset; next }
        /^      @@ / { print cyan $0 reset; next }
        /^      \+/ { print green $0 reset; next }
        /^      -/ { print red $0 reset; next }
        /^       / { print dim $0 reset; next }
        /^  \+/ { print green $0 reset; next }
        /^  -/ { print red $0 reset; next }
        /^  ~/ { print yellow $0 reset; next }
        /^  !/ { print yellow $0 reset; next }
        /^  no changes required$/ { print dim $0 reset; next }
        { print }
    '
}

USE_COLOR=0
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    USE_COLOR=1
elif [[ -n "${CLICOLOR_FORCE:-}" && "${CLICOLOR_FORCE}" != "0" ]]; then
    USE_COLOR=1
fi

PAGER_CMD="${ARCHDEVEL_PAGER:-${PAGER:-less -R -F}}"
if [[ -t 1 && "${PAGER_CMD}" != "cat" ]]; then
    if [[ "${USE_COLOR}" -eq 1 ]]; then
        "${ARCHDEVEL_BIN}" diff "$@" | colorize_diff | ${PAGER_CMD}
    else
        "${ARCHDEVEL_BIN}" diff "$@" | ${PAGER_CMD}
    fi
else
    if [[ "${USE_COLOR}" -eq 1 ]]; then
        "${ARCHDEVEL_BIN}" diff "$@" | colorize_diff
    else
        "${ARCHDEVEL_BIN}" diff "$@"
    fi
fi
