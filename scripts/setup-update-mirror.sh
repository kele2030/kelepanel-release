#!/usr/bin/env bash
# Dedicated SC Panel mirror for Linux/systemd; does not modify existing Nginx.
set -euo pipefail
test "$(id -u)" -eq 0 || { echo "请用 root 执行" >&2; exit 1; }
for cmd in nginx curl sha256sum flock systemctl ss mktemp runuser useradd getent; do
  command -v "$cmd" >/dev/null || { echo "缺少依赖: $cmd（未修改系统）" >&2; exit 1; }
done
PORT=18081
BASE=/var/lib/sc-panel-mirror
CONFIG=/etc/sc-panel-mirror
SYNC=/usr/local/sbin/sc-panel-mirror-sync
USER=scpanelmirror
if [[ -n "$(ss -H -ltn "sport = :$PORT")" ]] && ! systemctl is-active --quiet sc-panel-mirror-web.service; then
  echo "端口 $PORT 已被其他服务占用，未修改系统。" >&2
  exit 1
fi
if [[ ! -e "$CONFIG/.managed-sc-panel-mirror" ]]; then
  for path in "$BASE" "$CONFIG" "$SYNC" /etc/systemd/system/sc-panel-mirror-{web,sync}.service /etc/systemd/system/sc-panel-mirror-sync.timer; do
    [[ ! -e "$path" ]] || { echo "发现已有路径 $path，拒绝覆盖。" >&2; exit 1; }
  done
  if getent passwd "$USER" >/dev/null; then
    echo "已存在 $USER 用户，拒绝覆盖。" >&2
    exit 1
  fi
  useradd --system --no-create-home --shell /usr/sbin/nologin "$USER"
  install -d -m 0755 "$CONFIG"
  touch "$CONFIG/.managed-sc-panel-mirror"
fi
install -d -m 0755 -o "$USER" "$BASE" "$BASE/www" "$BASE/versions"
cat > "$SYNC" <<'SYNC_EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 022
base=/var/lib/sc-panel-mirror
origin=https://github.com/kele2030/kelepanel-release/releases
archive=pnc-panel-latest-linux-amd64.tar.gz
exec 9>"$base/sync.lock"
flock -n 9 || exit 0
download() {
  curl --proto '=https' --proto-redir '=https' --fail --location --silent --show-error --retry 2 --connect-timeout 15 --max-time 600 --output "$2" "$1"
}
sync_channel() (
  set -euo pipefail
  channel="$1"; url="$2"
  tmp="$(mktemp -d "$base/versions/.incoming.XXXXXXXX")"
  trap 'rm -rf -- "$tmp"' EXIT
  download "$url/$archive.sha256" "$tmp/$archive.sha256" || exit 1
  expected="$(awk 'NR==1 { print tolower($1); exit }' "$tmp/$archive.sha256")"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || exit 1
  dest="$base/versions/$channel-$expected"
  if [[ -f "$dest/$archive" && -f "$dest/$archive.sha256" && -f "$dest/install-controller.sh" ]] && [[ "$(sha256sum "$dest/$archive" | awk '{print $1}')" == "$expected" ]]; then
    if [[ "$(readlink "$base/www/$channel" || true)" == "$dest" ]]; then
      echo "$channel already current"
      exit 0
    fi
  else
    download "$url/$archive" "$tmp/$archive" || exit 1
    actual="$(sha256sum "$tmp/$archive" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] || { echo "$channel SHA256 mismatch" >&2; exit 1; }
    download "$url/install-controller.sh" "$tmp/install-controller.sh" || exit 1
    download "$url/$archive.sha256" "$tmp/check-again" || exit 1
    cmp "$tmp/$archive.sha256" "$tmp/check-again" || { echo "$channel changed during download; retry later" >&2; exit 1; }
    bash -n "$tmp/install-controller.sh" || exit 1
    rm "$tmp/check-again" || exit 1
    printf '%s  %s\n' "$expected" "$archive" > "$tmp/$archive.sha256" || exit 1
    chmod 0755 "$tmp" || exit 1
    [[ ! -e "$dest" ]] || { echo "$dest already exists but failed verification" >&2; exit 1; }
    mv "$tmp" "$dest" || exit 1
  fi
  ln -s "$dest" "$base/www/.$channel.next.$" || exit 1
  mv -Tf "$base/www/.$channel.next.$" "$base/www/$channel" || exit 1
  echo "$channel updated: $expected"
)
sync_channel testing "$origin/download/testing"
# No stable release exists until it is explicitly published. Keep last valid
# copy if publication or download temporarily fails.
if ! sync_channel stable "$origin/latest/download"; then
  echo "正式版暂不可用，保留原有副本。" >&2
fi
SYNC_EOF
chmod 0755 "$SYNC"
# Verify the first successful mirror download before exposing an HTTP service.
runuser -u "$USER" -- "$SYNC"
NGINX="$(command -v nginx)"
cat > "$CONFIG/nginx.conf" <<'NGINX_EOF'
worker_processes 1;
pid /run/sc-panel-mirror-web/nginx.pid;
error_log stderr warn;
events { worker_connections 256; }
http {
  access_log off;
  client_body_temp_path /run/sc-panel-mirror-web/client;
  proxy_temp_path /run/sc-panel-mirror-web/proxy;
  fastcgi_temp_path /run/sc-panel-mirror-web/fastcgi;
  uwsgi_temp_path /run/sc-panel-mirror-web/uwsgi;
  scgi_temp_path /run/sc-panel-mirror-web/scgi;
  server {
    listen 18081;
    server_name _;
    root /var/lib/sc-panel-mirror/www;
    autoindex off;
    location ~ ^/(testing|stable)/(pnc-panel-latest-linux-amd64\.tar\.gz(\.sha256)?|install-controller\.sh)$ {
      add_header Cache-Control "no-store" always;
      default_type application/octet-stream;
      try_files $uri =404;
    }
    location / { return 404; }
  }
}
NGINX_EOF
cat > /etc/systemd/system/sc-panel-mirror-web.service <<UNIT
[Unit]
Description=SC Panel dedicated update mirror HTTP server
After=network.target
[Service]
Type=simple
User=nobody
RuntimeDirectory=sc-panel-mirror-web
ExecStart=$NGINX -c $CONFIG/nginx.conf -g 'daemon off;'
Restart=on-failure
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/sc-panel-mirror-sync.service <<UNIT
[Unit]
Description=Sync verified SC Panel public release packages
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
User=$USER
ExecStart=$SYNC
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$BASE
PrivateTmp=yes
UNIT
cat > /etc/systemd/system/sc-panel-mirror-sync.timer <<'UNIT'
[Unit]
Description=Check SC Panel release mirror every five minutes
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Unit=sc-panel-mirror-sync.service
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now sc-panel-mirror-web.service sc-panel-mirror-sync.timer
curl --fail --silent --show-error --retry 4 --retry-connrefused "http://127.0.0.1:18081/testing/pnc-panel-latest-linux-amd64.tar.gz.sha256"
echo "已配置测试更新镜像，端口 18081。请检查云防火墙；正式环境建议通过 HTTPS 域名反代。"
