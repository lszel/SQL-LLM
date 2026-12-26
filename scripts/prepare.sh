#!/bin/sh
set -eu
query() {
  mariadb -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e "$1"
}
state=$(mariadb -N -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e "SELECT status FROM gg_model WHERE id=1")
runners=$(mariadb -N -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e "
  SELECT COUNT(*) FROM information_schema.routines
  WHERE routine_schema='gguf' AND routine_type='PROCEDURE'
    AND routine_name IN ('run_generated','run_prompt')")
if [ "$runners" != 2 ]; then
  mariadb -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf < /project/sql/run-prompt.sql
fi
if [ "$state" = ready ]; then
  echo "Model already prepared."
  exit 0
fi
if [ "$state" != indexed ]; then
  bash /project/scripts/fetch.sh
  echo "Checking GGUF parts and building the graph..."
  hex=$(od -An -v -tx1 /models/parts.json | tr -d ' \n')
  query "CALL gg_stage_parts(UNHEX('$hex')); CALL gg_convert();"
fi
if [ -f /models/Text2SQL-Q8_0.gguf ]; then
  bash -c 'rm -f -- /models/00{00..98}.bin /models/parts.json'
fi
echo "Preparing weight matrices in three connections and loading the tokenizer..."
pids=""
for i in 0 1 2; do
  query "CALL llm_prepare_partition($i,3)" &
  pids="$pids $!"
done
if [ "$(mariadb -N -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e 'SELECT COUNT(*) FROM gg_vocab')" = 0 ]; then
  query 'CALL gg_load_vocab();'
fi
if [ "$(mariadb -N -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf -e 'SELECT COUNT(*) FROM llm_merge')" = 0 ]; then
  query 'START TRANSACTION; CALL llm_dictionary(); COMMIT;'
fi
query 'CALL llm_small_init();'
failed=0
for pid in $pids; do
  if wait "$pid"; then echo "One weight partition complete."; else failed=1; fi
done
if [ "$failed" = 1 ]; then
  echo "Weight preparation failed. Check the errors above before retrying." >&2
  exit 1
fi
echo "Verifying the cache and compiling the execution plan..."
mariadb -h decoder -u"$MARIADB_USER" -p"$MARIADB_PASSWORD" gguf < "/project/sql/ask.sql"
query "CALL llm_verify_cache(); CALL gg_compile(NULL); UPDATE gg_model SET status='ready' WHERE id=1;"
query "SELECT architecture, tensor_count, status FROM gg_model;"
