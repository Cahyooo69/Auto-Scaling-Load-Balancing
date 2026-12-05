#!/bin/sh
set -u

# Dedicated Backup Server (wartiket_backup)
# Sumber data backup (NON-DESTRUCTIVE & TIDAK membebani Master Primary):
#   1. 3 Slave Read Replicas (db-shard1..3-replica) via pg_dump (role: app_reader)
#   2. Redis AOF/RDB Snapshot via read-only volume (/source/redis)
#   3. MinIO S3 Static Assets via read-only volume (/source/minio)

BACKUP_DIR="${BACKUP_DIR:-/backups}"
BACKUP_INTERVAL_SEC="${BACKUP_INTERVAL_SEC:-3600}"
BACKUP_RETENTION="${BACKUP_RETENTION:-7}"
DB_NAME="${DB_NAME:-wartiket_db}"
DB_READ_USER="${DB_READ_USER:-app_reader}"
DB_READ_PASSWORD="${DB_READ_PASSWORD:-reader_secret_2026}"
SLAVE_HOSTS="${SLAVE_HOSTS:-db-shard1-replica db-shard2-replica db-shard3-replica}"
REDIS_SOURCE_DIR="${REDIS_SOURCE_DIR:-/source/redis}"
MINIO_SOURCE_DIR="${MINIO_SOURCE_DIR:-/source/minio}"

mkdir -p "$BACKUP_DIR/db" "$BACKUP_DIR/redis" "$BACKUP_DIR/minio"

prune_old() {
  dir="$1"
  pattern="$2"
  # Keep only the newest $BACKUP_RETENTION archives per target
  ls -1t "$dir"/$pattern 2>/dev/null | awk "NR>$BACKUP_RETENTION" | while read -r old; do
    rm -f "$old"
  done
}

run_backup() {
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  db_ok=0
  db_total=0
  redis_ok=0
  minio_ok=0

  echo "[Backup][$ts] Memulai siklus backup terjadwal..."

  # 1. PostgreSQL Logical Dump dari 3 Slave Read Replicas (bukan Master)
  for host in $SLAVE_HOSTS; do
    db_total=$((db_total + 1))
    out="$BACKUP_DIR/db/${host}_${ts}.sql.gz"
    if PGPASSWORD="$DB_READ_PASSWORD" pg_isready -h "$host" -p 5432 -U "$DB_READ_USER" -d "$DB_NAME" >/dev/null 2>&1; then
      if PGPASSWORD="$DB_READ_PASSWORD" pg_dump -h "$host" -p 5432 -U "$DB_READ_USER" -d "$DB_NAME" --no-owner --no-privileges 2>/dev/null | gzip -c > "$out"; then
        db_ok=$((db_ok + 1))
        prune_old "$BACKUP_DIR/db" "${host}_*.sql.gz"
        echo "[Backup][$ts] OK DB Slave: $host -> $out"
      else
        rm -f "$out"
        echo "[Backup][$ts] WARN pg_dump gagal pada $host"
      fi
    else
      echo "[Backup][$ts] WARN Slave belum siap: $host"
    fi
  done

  # 2. Redis Snapshot (AOF + RDB dari volume read-only)
  if [ -d "$REDIS_SOURCE_DIR" ] && [ -n "$(ls -A "$REDIS_SOURCE_DIR" 2>/dev/null)" ]; then
    out_redis="$BACKUP_DIR/redis/redis_${ts}.tar.gz"
    if tar -czf "$out_redis" -C "$REDIS_SOURCE_DIR" . 2>/dev/null; then
      redis_ok=1
      prune_old "$BACKUP_DIR/redis" "redis_*.tar.gz"
      echo "[Backup][$ts] OK Redis AOF/RDB -> $out_redis"
    else
      rm -f "$out_redis"
    fi
  fi

  # 3. MinIO S3 Object Storage Assets (dari volume read-only)
  if [ -d "$MINIO_SOURCE_DIR" ] && [ -n "$(ls -A "$MINIO_SOURCE_DIR" 2>/dev/null)" ]; then
    out_minio="$BACKUP_DIR/minio/minio_${ts}.tar.gz"
    if tar -czf "$out_minio" -C "$MINIO_SOURCE_DIR" . 2>/dev/null; then
      minio_ok=1
      prune_old "$BACKUP_DIR/minio" "minio_*.tar.gz"
      echo "[Backup][$ts] OK MinIO S3 Assets -> $out_minio"
    else
      rm -f "$out_minio"
    fi
  fi

  status="OK"
  if [ "$db_ok" -lt "$db_total" ]; then
    status="DEGRADED"
  fi

  cat > "$BACKUP_DIR/latest-status.json" <<EOF
{"status":"$status","timestamp":"$ts","sources":{"dbSlaves":"$db_ok/$db_total","redisAofRdb":$redis_ok,"minioS3":$minio_ok},"retention":$BACKUP_RETENTION}
EOF
  echo "[Backup][$ts] Selesai (status=$status, dbSlaves=$db_ok/$db_total, redis=$redis_ok, minio=$minio_ok)"
}

if [ "${1:-}" = "--once" ]; then
  run_backup
  exit 0
fi

# Tunggu replika & seeding awal siap sebelum backup perdana
sleep "${BACKUP_INITIAL_DELAY_SEC:-25}"
while true; do
  run_backup
  sleep "$BACKUP_INTERVAL_SEC"
done
