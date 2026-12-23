#!/usr/bin/env bash
# turkish.sh <command...>: runs it with the locale tr_TR.UTF-8, whose
# letter case, sorting and decimal point are not C's. A system without
# that locale builds it for the run; one that cannot skips the command,
# saying so.
set -euo pipefail

if ! locale -a 2>/dev/null | grep -qiE '^tr_TR\.utf-?8$'; then
  LOCPATH=$(mktemp -d)
  trap 'rm -rf "$LOCPATH"' EXIT
  export LOCPATH
  if ! said=$(localedef -i tr_TR -f UTF-8 "$LOCPATH/tr_TR.UTF-8" 2>&1); then
    echo "skip - in Turkish: the system has no such locale, and building one failed: $said"
    exit 0
  fi
fi

LC_ALL=tr_TR.UTF-8 "$@"
