# gachamind 운영 Postgres = 공식 postgres:16 + WAL-G(연속 백업, 복구).
#
# 데이터의 원본은 S3 다. 인스턴스 디스크(/data/postgres)는 캐시일 뿐이라, core 인스턴스가 다른 AZ 에 새로 떠서
# 디스크가 비어 있으면 S3 의 마지막 베이스 백업 + 그 뒤 WAL 을 받아 복구한다(entrypoint.sh).
#   WALG_S3_PREFIX 가 없으면(로컬 compose) 그냥 공식 이미지처럼 동작한다.
#
# alpine 이 아니라 Debian(bookworm)인 이유: WAL-G 배포 바이너리가 glibc 용이다.
FROM postgres:16-bookworm

ARG WALG_VERSION=v3.0.10
ARG TARGETARCH
RUN set -eux; \
    case "$TARGETARCH" in arm64) a=aarch64 ;; amd64) a=amd64 ;; *) echo "unsupported $TARGETARCH"; exit 1 ;; esac; \
    apt-get update; apt-get install -y --no-install-recommends ca-certificates curl; \
    curl -fsSL -o /tmp/walg.tar.gz "https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-22.04-${a}.tar.gz"; \
    curl -fsSL -o /tmp/walg.sha "https://github.com/wal-g/wal-g/releases/download/${WALG_VERSION}/wal-g-pg-22.04-${a}.tar.gz.sha256"; \
    echo "$(cut -d' ' -f1 /tmp/walg.sha)  /tmp/walg.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/walg.tar.gz -C /tmp; \
    install -m 0755 "/tmp/wal-g-pg-22.04-${a}" /usr/local/bin/wal-g; \
    rm -rf /tmp/walg* /tmp/wal-g*; \
    apt-get purge -y curl; apt-get autoremove -y; rm -rf /var/lib/apt/lists/*; \
    wal-g --version

COPY entrypoint.sh /usr/local/bin/gachamind-entrypoint.sh
ENTRYPOINT ["gachamind-entrypoint.sh"]
