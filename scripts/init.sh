#!/bin/sh
set -eu
for script in /project/sql/[0-9]*.sql; do
  mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" gguf < "$script"
done
