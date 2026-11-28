#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# Query the local lakehouse with PySpark (free, no AWS account).
#
# The bronze Parquet and gold Delta tables the Day 1/2/3 jobs write live in
# LocalStack's S3, so a bare `pyspark` starts with no idea where `s3://` points.
# This script is run-glue.sh's query counterpart: it starts the same AWS Glue
# image with the same S3A + Delta wiring, but drops you into a shell where you
# can read those tables instead of running a shipped Glue job.
#
# Why a wrapper and not just a documented command: reading the lakehouse needs
# the S3A endpoint, path-style access, dummy credentials and the two Delta JARs
# -- eight --conf flags that are easy to mistype. They are exactly the flags
# run-glue.sh passes, so a query here reads exactly what the jobs wrote.
#
# Usage:
#   ./query-lake.sh                       # interactive PySpark shell
#   ./query-lake.sh -f query.py           # run a Python file (host path)
#   ./query-lake.sh -e 'SELECT ...'       # run one SQL statement, print it, exit
#   ./query-lake.sh <<'PY' ... PY         # run Python piped on stdin
#
# In the interactive shell `spark` is ready to use:
#   spark.read.format("delta").load("s3://ntaccelerate-hoang-985176/lake/gold/tickit/UserDim").show()
#
# PySpark only injects `spark` into the *interactive* namespace, so the
# non-interactive modes (file / stdin / -e) get a two-line bootstrap prepended
# that builds it -- a script passed with -f may therefore use `spark` directly.
#
# Everything else (image, mounts, endpoints, credentials) comes from
# docker-compose.yml, exactly as run-glue.sh does.
#
# Setup first:  docker compose -f infra/localstack/docker-compose.yml up -d
# and at least one Day 1/2/3 run, so there is something under lake/ to query
# (LocalStack keeps no state across a restart).
# -----------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE="$HERE/docker-compose.yml"

usage() {
  cat >&2 <<'EOF'
usage: query-lake.sh [ -f query.py | -e 'SQL' | <script on stdin> ]
  (no arguments)      interactive PySpark shell
  -f <file.py>        run a Python file from the host
  -e '<SQL>'          run one SQL statement, print the result, exit
  (script on stdin)   ./query-lake.sh <<'PY' ... PY
EOF
  exit 2
}

# The Delta JARs the gold tables need. Same two run-glue.sh passes; the fetch is
# idempotent, so this is a no-op once they are present.
"$HERE/fetch-jars.sh"

# The exact S3A + Delta wiring run-glue.sh gives the jobs. The endpoint stays a
# literal ${LOCALSTACK_ENDPOINT} so it is expanded inside the container, where
# compose sets it -- not here on the host. One addition over run-glue.sh: the
# Glue image's Spark defaults point its catalog at the *real* AWS Glue
# metastore, which a plain `spark.read` never touches but `spark.sql` does
# (it resolves the `default` database first). in-memory keeps SQL analysis
# local; nothing here uses a managed catalog table.
SPARK_CONF=" \
  --jars /home/glue_user/workspace/jars/delta-core_2.12-2.3.0.jar,/home/glue_user/workspace/jars/delta-storage-2.3.0.jar \
  --conf spark.sql.extensions=io.delta.sql.DeltaSparkSessionExtension \
  --conf spark.sql.catalog.spark_catalog=org.apache.spark.sql.delta.catalog.DeltaCatalog \
  --conf spark.sql.catalogImplementation=in-memory \
  --conf spark.hadoop.fs.s3.impl=org.apache.hadoop.fs.s3a.S3AFileSystem \
  --conf spark.hadoop.fs.s3a.impl=org.apache.hadoop.fs.s3a.S3AFileSystem \
  --conf spark.hadoop.fs.s3a.endpoint=\${LOCALSTACK_ENDPOINT} \
  --conf spark.hadoop.fs.s3a.path.style.access=true \
  --conf spark.hadoop.fs.s3a.connection.ssl.enabled=false \
  --conf spark.hadoop.fs.s3a.access.key=test \
  --conf spark.hadoop.fs.s3a.secret.key=test \
  --conf spark.hadoop.fs.s3a.aws.credentials.provider=org.apache.hadoop.fs.s3a.SimpleAWSCredentialsProvider"

# Prepended to every non-interactive run: PySpark's REPL creates this for you,
# a piped script does not, and a missing `spark` is the one easy trap here.
BOOTSTRAP=$'from pyspark.sql import SparkSession\nspark = SparkSession.builder.getOrCreate()\n'

# Feed a Python file to pyspark on stdin (-T: the input is a pipe, not a TTY).
run_stream() {
  docker compose -f "$COMPOSE" --profile tools run --rm -T \
    --entrypoint /bin/bash \
    glue -lc "exec /home/glue_user/spark/bin/pyspark ${SPARK_CONF}" < "$1"
}

sql=""
file=""
while [ $# -gt 0 ]; do
  case "$1" in
    -f) file="${2:?missing file after -f}"; shift 2 ;;
    -e) sql="${2:?missing SQL after -e}"; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$BOOTSTRAP" > "$tmp"

if [ -n "$sql" ]; then
  printf "spark.sql(r'''%s''').show(truncate=False)\n" "$sql" >> "$tmp"
  run_stream "$tmp"
elif [ -n "$file" ]; then
  [ -f "$file" ] || { echo "ERROR: no such file: $file" >&2; exit 1; }
  cat "$file" >> "$tmp"
  run_stream "$tmp"
elif [ ! -t 0 ]; then
  cat >> "$tmp"
  run_stream "$tmp"
else
  # Interactive: no stdin redirection, so the REPL injects `spark` itself. The
  # login shell lets the image's .bashrc set SPARK_HOME / PYTHONPATH.
  docker compose -f "$COMPOSE" --profile tools run --rm \
    --entrypoint /bin/bash \
    glue -lc "cd /home/glue_user/workspace && exec /home/glue_user/spark/bin/pyspark ${SPARK_CONF}"
fi
