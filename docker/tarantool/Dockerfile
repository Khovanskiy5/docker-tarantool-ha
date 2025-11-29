FROM tarantool/tarantool:2.11.5-centos7

# Переменные версий
ARG LUAROCKS_VER=3.12.2
ARG ETCD_VER=v3.3.11

# Установка репозитория Tarantool (требуется для cartridge и зависимостей)
COPY TarantoolRepoInstaller.sh /tmp/TarantoolRepoInstaller.sh
RUN VER=2 bash /tmp/TarantoolRepoInstaller.sh && rm -f /tmp/TarantoolRepoInstaller.sh

# Настройка базовых репозиториев и установка cartridge-cli, epel, curl, ca-certificates
RUN set -eux; \
    sed -i 's|^mirrorlist=|#mirrorlist=|g' /etc/yum.repos.d/CentOS-*; \
    sed -i 's|^#baseurl=http://mirror.centos.org|baseurl=http://vault.centos.org|g' /etc/yum.repos.d/CentOS-*; \
    yum install -y --setopt=tsflags=nodocs deltarpm epel-release curl ca-certificates cartridge-cli; \
    yum clean all

# Установка инструментов сборки и zsh с oh-my-zsh
RUN set -eux; \
    yum install -y --setopt=tsflags=nodocs \
        gcc gcc-c++ git make cmake cmake3 unzip curl wget netcat zsh python python-pip nodejs \
        libsodium-devel lua lua-devel zlib-devel readline-devel ncurses-devel openssl-devel libunwind-devel libicu-devel \
        gtk3 xorg-x11-server-Xvfb libXScrnSaver GConf2 alsa-lib lsof shadow-utils; \
    ln -sf /usr/bin/cmake3 /usr/bin/cmake; \
    sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended; \
    yum clean all; \
    rm -rf /var/cache /root/.cache

# Установка LuaRocks из исходников
RUN set -eux; \
    curl -fSL https://luarocks.github.io/luarocks/releases/luarocks-${LUAROCKS_VER}.tar.gz -o /tmp/luarocks.tar.gz; \
    tar -xzf /tmp/luarocks.tar.gz -C /tmp; \
    cd /tmp/luarocks-${LUAROCKS_VER}; \
    ./configure --with-lua=/usr --with-lua-include=/usr/include --prefix=/usr/local; \
    make && make install; \
    ln -sf /usr/local/bin/luarocks /usr/bin/luarocks; \
    ln -sf /usr/local/bin/luarocks-admin /usr/bin/luarocks-admin; \
    rm -rf /tmp/luarocks-${LUAROCKS_VER} /tmp/luarocks.tar.gz; \
    mkdir -p /usr/local/etc/luarocks

# Установка etcd
RUN set -eux; \
    curl -L https://github.com/etcd-io/etcd/releases/download/${ETCD_VER}/etcd-${ETCD_VER}-linux-amd64.tar.gz -o /tmp/etcd.tar.gz; \
    tar xzf /tmp/etcd.tar.gz -C /tmp; \
    mv /tmp/etcd-${ETCD_VER}-linux-amd64/etcd /usr/local/bin/; \
    mv /tmp/etcd-${ETCD_VER}-linux-amd64/etcdctl /usr/local/bin/; \
    rm -rf /tmp/etcd.tar.gz /tmp/etcd-${ETCD_VER}-linux-amd64

WORKDIR /usr/share/tarantool/cartridge_app

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh


RUN set -eux; \
    mkdir -p /etc/tarantool/rocks; \
    printf 'rocks_servers = { "/opt/.rocks/", "https://rocks.tarantool.org" }\n' > /etc/tarantool/rocks/config-5.1.lua

# Конфиг git по умолчанию (для операций, требующих user.name/email)
RUN git config --global user.name "Cartidge" && \
    git config --global user.email "cartridge@example.com"


