FROM postgres:16-alpine

RUN mkdir -p /backups/db /backups/redis /backups/minio
COPY backup.sh /usr/local/bin/backup.sh
RUN chmod +x /usr/local/bin/backup.sh

ENTRYPOINT ["/usr/local/bin/backup.sh"]
