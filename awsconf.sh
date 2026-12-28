#!/usr/bin/env bash
# Standalone Ubuntu installer. The upgrade script calls only the build mode.
set -euo pipefail
export LC_ALL=C
prefix=/usr/local/nginx
version=1.23.0
checksum=820acaa35b9272be9e9e72f6defa4a5f2921824709f8aa4772c78ab31ed94cd1
repo=https://github.com/skyplane23/nginx-rtmp-module.git
revision=486774276350cd6712464aba6b0898dbd1e08926

build() (
    cd "$1"
    archive=nginx-$version.tar.gz
    if [[ -f "$HOME/working/$archive" ]]; then
        cp "$HOME/working/$archive" "$archive"
    else
        curl -fsSL --retry 3 "https://nginx.org/download/$archive" -o "$archive"
    fi
    echo "$checksum  $archive" | sha256sum -c -
    tar -xzf "$archive" --no-same-owner
    echo "Building $repo at $revision"
    git init -q --bare module.git
    GIT_TERMINAL_PROMPT=0 git --git-dir=module.git fetch -q --depth=1 "$repo" "$revision"
    test "$(git --git-dir=module.git rev-parse FETCH_HEAD)" = "$revision"
    git --git-dir=module.git archive --prefix=nginx-rtmp-module-master/ "$revision" | tar -xf -
    cd "nginx-$version"
    ./configure --with-http_ssl_module --add-module=../nginx-rtmp-module-master \
        --with-http_secure_link_module --with-http_auth_request_module >../configure.log
    make -j2 >../make.log
    make install DESTDIR="$PWD/../stage" >../install.log
    ../stage/usr/local/nginx/sbin/nginx -V
)

if [[ ${1:-} == build ]]; then
    [[ $# == 2 && -d $2 && -z $(ls -A "$2") ]] || { echo "Expected an empty build directory" >&2; exit 1; }
    build "$2"
    exit 0
fi
[[ $# == 0 && $EUID == 0 ]] || { echo "Run as root: bash awsconf.sh" >&2; exit 1; }
if [[ -e $prefix || -e /etc/init.d/nginx || -e /etc/systemd/system/nginx.service ]] ||
    systemctl cat nginx.service >/dev/null 2>&1 || command -v nginx >/dev/null; then
    echo "Existing Nginx detected. Use awsconf-upgrade.sh instead." >&2
    exit 1
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends build-essential libpcre3-dev zlib1g-dev libssl-dev \
    git ca-certificates curl ffmpeg
work=$(mktemp -d)
echo "Build directory: $work"
build "$work"
candidate="$work/stage$prefix"
# Loopback only until the operator configures ingest restrictions and HTTPS.
cat >"$candidate/conf/nginx.conf" <<'NGINX'
user www-data;
worker_processes auto;
events { worker_connections 10240; }
rtmp_auto_push on;
rtmp {
    server {
        listen 127.0.0.1:1935;
        application show {
            live on;
            hls on;
            hls_nested on;
            hls_path /mnt/hls;
            hls_playlist_length 1m;
            hls_variant_dynamic on;
            hls_variant_timeout 15s;
            hls_variant _low BANDWIDTH=2000000,RESOLUTION=960x540;
            hls_variant _high BANDWIDTH=3000000,RESOLUTION=1280x720;
        }
    }
}
http {
    include mime.types;
    server {
        listen 127.0.0.1:8080;
        location /hls/ {
            root /mnt;
            types {
                application/vnd.apple.mpegurl m3u8;
                video/mp2t ts;
            }
            add_header Cache-Control no-cache;
        }
    }
}
NGINX
if [[ ! -d /mnt/hls ]]; then install -d -o www-data -g www-data /mnt/hls; fi
"$candidate/sbin/nginx" -t -p "$candidate/" -c conf/nginx.conf
cp -aT "$candidate" "$prefix"
cat >/etc/systemd/system/nginx.service <<'UNIT'
[Unit]
Description=Nginx with RTMP and dynamic HLS
After=network.target

[Service]
Type=forking
PIDFile=/usr/local/nginx/logs/nginx.pid
ExecStartPre=/usr/local/nginx/sbin/nginx -t
ExecStart=/usr/local/nginx/sbin/nginx
ExecReload=/usr/local/nginx/sbin/nginx -s reload
LimitNOFILE=65536
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now nginx
echo "Local RTMP on 127.0.0.1:1935/show and HLS on http://127.0.0.1:8080/hls/"
