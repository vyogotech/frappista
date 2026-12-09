# Stage 1: Base image with tools and dependencies
FROM almalinux:9 AS builder
USER root
ARG TARGETARCH
# SLIM_IMAGE=true: no docs or optional extras for system packages, and a 16 MB
# InnoDB redo log (MariaDB default 96 MB). Off by default.
ARG SLIM_IMAGE=false

ENV APP_ROOT=/opt/app-root \
    MYSQL_UID=27 \
    FRAPPE_UID=1001

# Set labels
LABEL maintainer="Dev <dev@vyogolabs.tech>"
LABEL io.k8s.description="Single Node Environment for ERPNext" \
     io.k8s.display-name="Frappe Single node env for Devs" \
     io.openshift.expose-services="8080:http" \
     io.openshift.tags="ERPNext,Single Node" \
     io.openshift.s2i.scripts-url=image:///usr/libexec/s2i \
     maintainer="vyogolabs.tech <dev@vyogolabs.tech>"

# Install base dependencies
RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    SLIM="" && if [ "$SLIM_IMAGE" = "true" ]; then SLIM="--setopt=install_weak_deps=False --nodocs"; fi && \
    dnf -y module enable mariadb:10.11 && \
    dnf install -y $SLIM mariadb mariadb-server mariadb-server-utils mariadb-devel && \
    mkdir -p /var/lib/mysql && \
    mkdir -p /var/run/mariadb && \
    chown -R ${MYSQL_UID}:${MYSQL_UID} /var/lib/mysql /var/run/mariadb && \
    chmod 755 /var/lib/mysql /var/run/mariadb && \
    useradd -u ${FRAPPE_UID} -r -g 0 -d /home/frappe -s /sbin/nologin -c "Default Application User" default && \
    mkdir -p /home/frappe && \
    chown ${FRAPPE_UID}:0 /home/frappe && \
    dnf -y $SLIM install https://dl.fedoraproject.org/pub/epel/epel-release-latest-9.noarch.rpm \
    wget \
    vim \
    git \
    gcc \
    libffi-devel \
    libxml2-devel \
    libxslt-devel \
    openssl-devel \
    bzip2-devel \
    zlib-devel \
    ncurses-devel \
    xz-devel \
    libuuid-devel \
    file \
    procps-ng \
    mariadb-connector-c-devel && \
    rm -rf /mnt/rootfs/var/cache/* /mnt/rootfs/var/log/dnf* /mnt/rootfs/var/log/dnf.*

# Install wkhtmltopdf
RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    SLIM="" && if [ "$SLIM_IMAGE" = "true" ]; then SLIM="--setopt=install_weak_deps=False --nodocs"; fi && \
    dnf -y $SLIM install jq && \
    dnf -y $SLIM install xorg-x11-fonts-75dpi && \
    dnf -y $SLIM install https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox-0.12.6.1-3.almalinux9.$(uname -m).rpm && \
    dnf clean all

# Setup Redis — compile from source with MALLOC=libc to avoid jemalloc segfaults
# under QEMU emulation (e.g. running amd64 images on Apple Silicon Macs).
ENV REDIS_VERSION=7 \
    REDIS_SOURCE_VERSION=7.2.7 \
    HOME=/var/lib/redis
RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    getent group redis &> /dev/null || groupadd -r redis &> /dev/null && \
    usermod -l redis -aG redis -c 'Redis Server' default &> /dev/null && \
    SLIM="" && if [ "$SLIM_IMAGE" = "true" ]; then SLIM="--setopt=install_weak_deps=False --nodocs"; fi && \
    dnf -y $SLIM install policycoreutils make gcc && \
    dnf -y clean all --enablerepo='*'

RUN --mount=type=cache,id=redis-${REDIS_SOURCE_VERSION}-${TARGETARCH},target=/tmp/redis-build \
    cd /tmp/redis-build && \
    if [ ! -f Makefile ]; then \
        curl -fsSL "https://download.redis.io/releases/redis-${REDIS_SOURCE_VERSION}.tar.gz" | tar xzf - --strip-components=1; \
    fi && \
    make MALLOC=libc CFLAGS="-fno-lto" -j$(nproc) && \
    make install PREFIX=/usr

RUN redis-server --version | grep -qe "^Redis server v=$REDIS_VERSION\." && echo "Found VERSION $REDIS_VERSION" && \
    mkdir -p /var/lib/redis/data && chown -R redis.0 /var/lib/redis && \
    [[ "$(id redis)" == "uid=1001(redis)"* ]] && usermod -l frappe -u 1001 -d /home/frappe -m -c "Frappe Bench" redis

# Setup Python
ENV PYTHON_VERSION=3.14 \
    PATH=$HOME/.local/bin/:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONIOENCODING=UTF-8 \
    LC_ALL=C.UTF-8 \
    LANG=C.UTF-8 \
    CNB_STACK_ID=com.redhat.stacks.ubi9-python-311 \
    CNB_USER_ID=1001 \
    CNB_GROUP_ID=0 \
    PIP_NO_CACHE_DIR=off

RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    INSTALL_PKGS="python3.14 python3.14-devel python3.14-pip" && \
    dnf -y --setopt=tsflags=nodocs install $INSTALL_PKGS && \
    rpm -V $INSTALL_PKGS && \
    alternatives --install /usr/bin/python python /usr/bin/python3.14 1 && \
    alternatives --set python /usr/bin/python3.14 && \
    ln -sf /usr/bin/python3.14 /usr/bin/python3 && \
    ln -sf /usr/bin/python3.14 /usr/bin/python3-config && \
    python3.14 -m pip install --no-cache-dir --upgrade pip && \
    dnf -y clean all --enablerepo='*'

# Setup Node.js and Yarn
ENV NPM_RUN=start \
    PLATFORM="el9" \
    NODEJS_VERSION=24 \
    NAME=nodejs \
    NVM_DIR=/usr/local/nvm \
    NPM_CONFIG_PREFIX=$HOME/.npm-global \
    PATH=$HOME/node_modules/.bin/:$HOME/.npm-global/bin/:$PATH

RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    INSTALL_PKGS="nodejs nodejs-nodemon nodejs-full-i18n npm findutils tar which" && \
    dnf -y module disable nodejs && \
    dnf -y module enable nodejs:$NODEJS_VERSION && \
    dnf -y --nodocs --setopt=install_weak_deps=0 install $INSTALL_PKGS && \
    node -v | grep -qe "^v$NODEJS_VERSION\." && echo "Found VERSION $NODEJS_VERSION" && \
    npm install -g --no-audit --no-fund --loglevel=error yarn && \
    dnf clean all && \
    rm -rf /mnt/rootfs/var/cache/* /mnt/rootfs/var/log/dnf* /mnt/rootfs/var/log/dnf.*

# Setup Nginx
ENV NAME=nginx \
    NGINX_VERSION=1.22 \
    NGINX_SHORT_VER=122 \
    VERSION=0 \
    NGINX_CONFIGURATION_PATH=${APP_ROOT}/etc/nginx.d \
    NGINX_CONF_PATH=/etc/nginx/nginx.conf \
    NGINX_DEFAULT_CONF_PATH=${NGINX_APP_ROOT}/etc/nginx.default.d \
    NGINX_CONTAINER_SCRIPTS_PATH=/usr/share/container-scripts/nginx \
    NGINX_APP_ROOT=${APP_ROOT} \
    NGINX_LOG_PATH=/var/log/nginx \
    NGINX_PERL_MODULE_PATH=${APP_ROOT}/etc/perl

RUN --mount=type=cache,id=dnf-${TARGETARCH},target=/var/cache/dnf,uid=0,gid=0 \
    dnf -y module enable nginx:$NGINX_VERSION && \
    INSTALL_PKGS="nginx" && \
    dnf install -y --setopt=tsflags=nodocs $INSTALL_PKGS && \
    rpm -V $INSTALL_PKGS && \
    nginx -v 2>&1 | grep -qe "nginx/$NGINX_VERSION\." && echo "Found VERSION $NGINX_VERSION" && \
    sed -i 's/listen       80;/listen       8080;/' /etc/nginx/nginx.conf && \
    sed -i 's/listen       \[::\]:80;/listen       \[::\]:8080;/' /etc/nginx/nginx.conf && \
    sed -i 's/user  nginx;/user frappe/g' /etc/nginx/nginx.conf && \
    dnf -y clean all --enablerepo='*' && \
    mkdir -p ${NGINX_APP_ROOT}/etc/nginx.d/ && \
    mkdir -p ${NGINX_APP_ROOT}/etc/nginx.default.d/ && \
    mkdir -p ${NGINX_APP_ROOT}/src/nginx-start/ && \
    mkdir -p ${NGINX_CONTAINER_SCRIPTS_PATH}/nginx-start && \
    mkdir -p ${NGINX_LOG_PATH} && \
    mkdir -p ${NGINX_PERL_MODULE_PATH} && \
    chown -R 1001:0 ${NGINX_CONF_PATH} && \
    chown -R 1001:0 ${NGINX_APP_ROOT}/etc && \
    chown -R 1001:0 ${NGINX_APP_ROOT}/src/nginx-start/ && \
    chown -R 1001:0 ${NGINX_CONTAINER_SCRIPTS_PATH}/nginx-start && \
    chown -R 1001:0 /var/lib/nginx /var/log/nginx /run && \
    chmod    ug+rw  ${NGINX_CONF_PATH} && \
    chmod -R ug+rwX ${NGINX_APP_ROOT}/etc && \
    chmod -R ug+rwX ${NGINX_APP_ROOT}/src/nginx-start/ && \
    chmod -R ug+rwX ${NGINX_CONTAINER_SCRIPTS_PATH}/nginx-start && \
    chmod -R ug+rwX /var/lib/nginx /var/log/nginx /run && \
    chown -R 1001:0 /var && \
    chmod -R ug+rwX /var && touch /help.1

# Stage 2: S2I scripts and Frappe setup
FROM builder AS final
USER root
ARG SLIM_IMAGE=false

# Set the environment variable for MySQL
ENV MYSQL_ROOT_PASSWORD=ChangeMe

# Handle S2I scripts
RUN if [ -f /usr/libexec/s2i/assemble ]; then mv /usr/libexec/s2i/assemble /usr/libexec/s2i/assemble.original; fi && \
    if [ -f /usr/libexec/s2i/run ]; then mv /usr/libexec/s2i/run /usr/libexec/s2i/run.original; fi

# Copy and setup S2I scripts
COPY --chown=1001:0 ./s2i/bin/* /usr/libexec/s2i/
COPY config/50-innodb-log.cnf /tmp/50-innodb-log.cnf
RUN chmod +x /usr/libexec/s2i/* && \
    chown 1001:0 /usr/libexec/s2i/* && \
    if [ "$SLIM_IMAGE" = "true" ]; then mv /tmp/50-innodb-log.cnf /etc/my.cnf.d/; else rm /tmp/50-innodb-log.cnf; fi

# Pre-create cache directories and set ownership so frappe user can write
RUN mkdir -p /var/lib/redis/.cache /home/frappe/.cache /var/lib/redis/.npm /home/frappe/.npm && \
    chown -R 1001:0 /var/lib/redis /home/frappe && \
    chmod -R ug+rwx /var/lib/redis /home/frappe

ENV CYPRESS_INSTALL_BINARY=0

# Switch to frappe user for application setup
USER frappe

# Install Frappe bench and dependencies
# frappe-bench >= 5.22 hard-codes `uv venv` during `bench init`.
# Pin to the last pre-uv bench series so the image follows the standard
# Python virtualenv flow instead of requiring an emulation-sensitive Rust binary.
RUN --mount=type=cache,id=pip-${TARGETARCH},target=/var/lib/redis/.cache/pip,uid=1001,gid=0 \
    --mount=type=cache,id=pip-home-${TARGETARCH},target=/home/frappe/.cache/pip,uid=1001,gid=0 \
    pip install --no-cache-dir "click<8.2" "frappe-bench==5.21.5" redis mysql-connector-python

# Setup Frappe
WORKDIR /home/frappe
ARG FRAPPE_BRANCH=version-16
# v2 change 9 switch: remove sub-frontend build tools after building (sandbox images).
ARG TRIM_BUILD_TOOLS=false
ARG FRAPPE_PATH=https://github.com/frappe/frappe
ENV FRAPPE_BRANCH=${FRAPPE_BRANCH}

RUN --mount=type=cache,id=pip-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.cache/pip,uid=1001,gid=0 \
    --mount=type=cache,id=uv-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.cache/uv,uid=1001,gid=0 \
    --mount=type=cache,id=yarn-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.cache/yarn,uid=1001,gid=0 \
    --mount=type=cache,id=nodegyp-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.cache/node-gyp,uid=1001,gid=0 \
    --mount=type=cache,id=npm-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.npm,uid=1001,gid=0 \
    --mount=type=cache,id=cypress-${FRAPPE_BRANCH}-${TARGETARCH},target=/var/lib/redis/.cache/Cypress,uid=1001,gid=0 \
    --mount=type=cache,id=pip-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.cache/pip,uid=1001,gid=0 \
    --mount=type=cache,id=uv-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.cache/uv,uid=1001,gid=0 \
    --mount=type=cache,id=yarn-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.cache/yarn,uid=1001,gid=0 \
    --mount=type=cache,id=nodegyp-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.cache/node-gyp,uid=1001,gid=0 \
    --mount=type=cache,id=npm-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.npm,uid=1001,gid=0 \
    --mount=type=cache,id=cypress-home-${FRAPPE_BRANCH}-${TARGETARCH},target=/home/frappe/.cache/Cypress,uid=1001,gid=0 \
    echo "using version ${FRAPPE_BRANCH}" && bench init \
    --frappe-branch=${FRAPPE_BRANCH} \
    --frappe-path=${FRAPPE_PATH} \
    --no-backups \
    --skip-redis-config-generation \
    --verbose \
    /home/frappe/frappe-bench && \
    cd /home/frappe/frappe-bench && \
    find apps -mindepth 1 -path "*/.git" | xargs rm -fr && \
    if [ "$TRIM_BUILD_TOOLS" = "true" ]; then rm -rf apps/frappe/flow/node_modules; fi && \
    chown -R 1001:0 . && chmod -R ug+rwX . && \
    bench set-config --global redis_cache "redis://localhost:6379" && \
    bench set-config --global redis_queue "redis://localhost:6379" && \
    bench set-config --global redis_socketio "redis://localhost:6379"

# Clean any unmounted cache and ensure cache directory is present with proper ownership
USER root
RUN rm -rf /var/lib/redis/.cache/* /home/frappe/.cache/* /root/.cache/* /var/lib/redis/.npm/* /home/frappe/.npm/* /root/.npm/* 2>/dev/null || true && \
    mkdir -p /var/lib/redis/.cache /home/frappe/.cache && \
    chown -R 1001:0 /var/lib/redis/.cache /home/frappe/.cache
USER frappe

# Expose ports
EXPOSE 8000

# Set final workdir
WORKDIR /home/frappe/frappe-bench

# Set entrypoint
CMD ["/usr/libexec/s2i/usage"]