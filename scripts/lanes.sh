#!/bin/sh
set -eu
# Number of execution lanes includes the caller.
if [ "$#" -eq 0 ]; then set -- 16; fi
case "${1:-}" in 2|4|8|16|32|36|64|128) ;; *) echo "usage: sh lanes.sh 2|4|8|16|32|36|64|128 [seconds]" >&2; exit 1;; esac
seconds=${2:-300}
case "$seconds" in *[!0-9]*) exit 1;; esac
i=1
pids=""
while [ "$i" -lt "$1" ]; do
  mariadb -h decoder -N -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e "CALL llm_lane($i,$seconds)" &
  pids="$pids $!"
  if [ $((i % 8)) -eq 0 ]; then sleep 0.2; fi
  i=$((i+1))
done
for pid in $pids; do wait "$pid"; done
