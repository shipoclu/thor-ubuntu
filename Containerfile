FROM docker.io/library/ubuntu:26.04
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates dosfstools e2fsprogs fdisk file kmod openssl util-linux \
    && rm -rf /var/lib/apt/lists/*
