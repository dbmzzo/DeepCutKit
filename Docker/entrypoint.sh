#!/bin/sh
# Keeps an archive: follows the shows /data/archive.yaml names, checks them, and keeps what
# the file says of each, again and again. Given a command, runs deepcut with it instead:
#   docker compose run --rm deepcut search "some words"
#
# The file (Docker/archive.example.yaml) is read again at every check, so a change to it
# needs no restart. A show taken out of it is no longer kept; what is on disk stays.
#
#   DEEPCUT_CONFIG     the file, if not /data/archive.yaml
#   DEEPCUT_INTERVAL   how long between checks where the file has no "interval:": 30m, 6h
#                      (the default), 1d, or seconds; "once" checks once and ends
#   DEEPCUT_DRY_RUN    set to anything: say how much room the archive would take, show by
#                      show, fetch no episode and end

if [ "$#" -gt 0 ]; then
    exec deepcut "$@"
fi

config="${DEEPCUT_CONFIG:-/data/archive.yaml}"

say() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

seconds() {
    case "$1" in
        *s) echo "${1%s}" ;;
        *m) echo $(( ${1%m} * 60 )) ;;
        *h) echo $(( ${1%h} * 3600 )) ;;
        *d) echo $(( ${1%d} * 86400 )) ;;
        *) echo "$1" ;;
    esac
}

trap 'say "Stopping."; exit 0' TERM INT

while :; do
    if [ -f "$config" ]; then
        deepcut archive "$config" ${DEEPCUT_DRY_RUN:+--dry-run} \
            || say "Not everything could be kept; it is tried again next time."
    else
        say "No $config: it says which shows to keep. Docker/archive.example.yaml is one to start from."
    fi

    [ -n "$DEEPCUT_DRY_RUN" ] && exit 0
    # The file's own interval, where it gives one, else the environment's.
    interval=$(sed -n 's/^interval:[[:space:]]*\([^[:space:]#]*\).*/\1/p' "$config" 2> /dev/null | head -1)
    interval="${interval:-${DEEPCUT_INTERVAL:-6h}}"
    [ "$interval" = once ] && exit 0
    # Slept in the background so a stop is answered at once.
    sleep "$(seconds "$interval")" &
    wait $!
done
