#!/usr/bin/env bash
# Time the steps of a rebuild (docs/rebuild.md).
#   scripts/timing.sh start          start the clock
#   scripts/timing.sh mark <step>    a step has just finished (does nothing before "start")
#   scripts/timing.sh report         show how long each step took
set -euo pipefail

log=${TIMING_LOG:-$HOME/rebuild-lab/timing.log}

show() { printf '%3dm %02ds' $(($1 / 60)) $(($1 % 60)); }

case "${1:-}" in
  start)
    mkdir -p "$(dirname "$log")"
    if [ -e "$log" ]; then mv "$log" "$log.$(date +%Y%m%d-%H%M%S)"; fi
    printf '%s\tstart\n' "$(date +%s)" > "$log"
    echo "Clock started $(date '+%F %T')"
    ;;
  mark)
    [ -n "${2:-}" ] || { echo "usage: $0 mark <step>" >&2; exit 2; }
    [ -e "$log" ] || exit 0
    printf '%s\t%s\n' "$(date +%s)" "$2" >> "$log"
    ;;
  report)
    [ -e "$log" ] || { echo "no timing log, run: $0 start" >&2; exit 1; }
    first='' prev=''
    while IFS=$'\t' read -r at step; do
      if [ -z "$first" ]; then
        first=$at
      else
        echo "$(show $((at - prev)))  $step"
      fi
      prev=$at
    done < "$log"
    echo "$(show $((prev - first)))  TOTAL"
    ;;
  *)
    echo "usage: $0 start | mark <step> | report" >&2; exit 2 ;;
esac
