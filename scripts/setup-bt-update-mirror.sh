#!/usr/bin/env bash
# SC Panel mirror site for an existing BaoTa Nginx installation.
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "请用 root 执行" >&2; exit 1; }
NGINX=/www/server/nginx/sbin/nginx
NGINX_CONF=/www/server/nginx/conf/nginx.conf
VHOST_DIR=/www/server/panel/vhost/nginx
VHOST="$VHOST_DIR/sc-panel-update-mirror.conf"
PORT=18081
BASE=/var/lib/sc-panel-bt-mirror
CONFIG=/etc/sc-panel-bt-mirror
SYNC=/usr/local/sbin/sc-panel-bt-mirror-sync
USER=scpanelbtmirror

for cmd in curl sha256sum flock systemctl ss mktemp runuser useradd getent; do
  command -v "$cmd" >/dev/null || { echo "缺少依赖: $cmd（未修改系统）" >&2; exit 1; }
done
if [[ ! -x "$NGINX" || ! -f "$NGINX_CONF" || ! -d "$VHOST_DIR" ]]; then
  echo "未找到标准宝塔 Nginx 路径，未修改系统。" >&2
  exit 1
fi
if [[ -e "$VHOST" ]] && ! grep -Fx '# SC-PANEL-BT-MIRROR managed v1' "$VHOST" >/dev/null; then
  echo "已有同名站点配置，拒绝覆盖：$VHOST" >&2
  exit 1
fi
if [[ ! -e "$VHOST" && -n "$(ss -H -ltn "sport = :$PORT")" ]]; then
  echo "端口 $PORT 已被占用，未修改系统。" >&2
  exit 1
fi
# Verify existing configuration and include path before touching any file.
"$NGINX" -t -c "$NGINX_CONF"
if ! "$NGINX" -T -c "$NGINX_CONF" 2>/dev/null | grep -E '^[[:space:]]*include[[:space:]]+/www/server/panel/vhost/nginx/\*\.conf[[:space:]]*;' >/dev/null; then
  echo "宝塔主配置未包含标准虚拟主机目录，未修改系统。" >&2
  exit 1
fi
if [[ ! -e "$CONFIG/.managed-sc-panel-bt-mirror" ]]; then
  for path in "$BASE" "$CONFIG" "$SYNC" /etc/systemd/system/sc-panel-bt-mirror-sync.service /etc/systemd/system/sc-panel-bt-mirror-sync.timer; do
    [[ ! -e "$path" ]] || { echo "发现已有路径 $path，拒绝覆盖。" >&2; exit 1; }
  done
  if getent passwd "$USER" >/dev/null; then
    echo "已存在 $USER 用户，拒绝覆盖。" >&2
    exit 1
  fi
  useradd --system --no-create-home --shell /usr/sbin/nologin "$USER"
  install -d -m 0755 "$CONFIG"
  touch "$CONFIG/.managed-sc-panel-bt-mirror"
fi
install -d -m 0755 -o "$USER" "$BASE" "$BASE/www" "$BASE/versions"
cat > "$SYNC" <<'SYNC_EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 022
base=/var/lib/sc-panel-bt-mirror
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

# Download and verify the initial release BEFORE registering the new site.
runuser -u "$USER" -- "$SYNC"
if [[ ! -e "$VHOST" ]]; then
  tmp="$(mktemp "$VHOST_DIR/.sc-panel-update.XXXXXXXX")"
  cat > "$tmp" <<'VHOST_EOF'
# SC-PANEL-BT-MIRROR managed v1
server {
    listen 18081;
    server_name _;
    root /var/lib/sc-panel-bt-mirror/www;
    autoindex off;
    access_log off;
    location ~ ^/(testing|stable)/(pnc-panel-latest-linux-amd64\.tar\.gz(\.sha256)?|install-controller\.sh)$ {
        add_header Cache-Control "no-store" always;
        default_type application/octet-stream;
        try_files $uri =404;
    }
    location / { return 404; }
}
VHOST_EOF
  chmod 0644 "$tmp"
  # No other website configuration is replaced.
  mv -n "$tmp" "$VHOST"
  if [[ -e "$tmp" ]]; then
    rm -f "$tmp"
    echo "站点配置同时被创建，停止部署。" >&2
    exit 1
  fi
  if ! "$NGINX" -t -c "$NGINX_CONF"; then
    rm "$VHOST"
    echo "新配置未通过检查，已撤回新增配置；其他站点未修改。" >&2
    exit 1
  fi
  if ! "$NGINX" -s reload -c "$NGINX_CONF"; then
    rm "$VHOST"
    echo "Nginx reload 失败，已撤回新增配置。" >&2
    exit 1
  fi
else
  "$NGINX" -t -c "$NGINX_CONF"
  "$NGINX" -s reload -c "$NGINX_CONF"
fi
cat > /etc/systemd/system/sc-panel-bt-mirror-sync.service <<UNIT
[Unit]
Description=Sync verified SC Panel public release packages for BaoTa Nginx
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
cat > /etc/systemd/system/sc-panel-bt-mirror-sync.timer <<'UNIT'
[Unit]
Description=Check SC Panel release mirror every five minutes
[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
Unit=sc-panel-bt-mirror-sync.service
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now sc-panel-bt-mirror-sync.timer
curl --fail --silent --show-error --retry 4 --retry-connrefused "http://127.0.0.1:18081/testing/pnc-panel-latest-linux-amd64.tar.gz.sha256"
echo "已配置宝塔测试更新镜像，端口 18081。请检查云防火墙与宝塔安全规则。"
