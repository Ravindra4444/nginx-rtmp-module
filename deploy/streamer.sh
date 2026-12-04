#!/usr/bin/env bash
#
# streamer: nginx (apt) + H.265-capable nginx-rtmp-module, encoders push RTMP
#           with any stream key -> HLS + 15-minute MP4 recordings -> GCS + backend.
#
# Works on Debian/Ubuntu/Raspberry Pi OS, amd64 / arm64 / armhf.
#
#   sudo ./deploy/streamer.sh install            # first time (run from the repo clone)
#   push:  rtmp://<server>/lens/<stream key>
#   sudo streamer status
#   sudo streamer help                           # all commands
#
# See docs/STREAMER-INSTALL.md for the full explanation.

set -euo pipefail

CONF_DIR=/etc/streamer
CONF=${STREAMER_CONF:-$CONF_DIR/streamer.conf}
CAM_DIR=$CONF_DIR/cameras
OPT=/opt/streamer
SELF_DST=/usr/local/sbin/streamer
UNIT_DIR=/etc/systemd/system
RTMP_CONF=/etc/nginx/streamer-rtmp.conf
NGINX_CONF=/etc/nginx/nginx.conf
MOD_NAME=ngx_rtmp_module.so
DEFAULT_REPO=https://github.com/Ravindra4444/nginx-rtmp-module.git
DEFAULT_BRANCH=master
GCS_KEY=$CONF_DIR/gcs-key.json
# rclone remotes + credentials live here (root-only), never in the git repo
export RCLONE_CONFIG=$CONF_DIR/rclone.conf
# Don't list/create the bucket before uploading: a service account that may only
# write objects (Storage Object Creator, like svs needed) must still be able to upload.
export RCLONE_GCS_NO_CHECK_BUCKET=true

# ------------------------------------------------------------------ helpers
log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarn:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "run with sudo"; }

script_path() { readlink -f "${BASH_SOURCE[0]}"; }

# defaults, then /etc/streamer/streamer.conf overrides them
load_conf() {
    MODULE_SRC=""
    REPO=$DEFAULT_REPO
    BRANCH=$DEFAULT_BRANCH
    RTMP_PORT=1935
    HTTP_PORT=8080
    HLS_DIR=/var/www/stream/hls
    HLS_FRAGMENT=2s
    HLS_PLAYLIST=12s
    REC_DIR=/var/rec
    SEGMENT=15m
    APP="lens"
    ALLOW_PUBLISH="all"
    STAT_ALLOW="127.0.0.1 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 ::1 fe80::/10 fc00::/7"
    REMOTE=""
    REMOTE_PREFIX="video-archive"
    RCLONE_FLAGS=""
    LENS_URL=""
    PROVIDER="gcp"
    RECORDING="on"
    UPLOAD="on"
    LENS="on"
    RETENTION_DAYS=7
    HOLD_NGINX=yes
    # shellcheck disable=SC1090
    [ -f "$CONF" ] && . "$CONF"
    return 0
}

# Same file is read by bash (source) and by systemd (EnvironmentFile):
# KEY="value" only, no expansions.
save_conf() {
    mkdir -p "$CONF_DIR"
    chmod 755 "$CONF_DIR"
    cat > "$CONF" <<EOF
# streamer settings. After editing run:  sudo streamer apply
# (KEY="value" only: this file is also read by systemd)

# where the module source lives, and where 'streamer rebuild --pull' pulls from
MODULE_SRC="$MODULE_SRC"
REPO="$REPO"
BRANCH="$BRANCH"

RTMP_PORT="$RTMP_PORT"
HTTP_PORT="$HTTP_PORT"

# HLS live output: http://<server>:HTTP_PORT/hls/<camera>.m3u8
HLS_DIR="$HLS_DIR"
HLS_FRAGMENT="$HLS_FRAGMENT"
HLS_PLAYLIST="$HLS_PLAYLIST"

# recordings: REC_DIR/live (being written, FLV) -> REC_DIR/outbox/<camera>/*.mp4
REC_DIR="$REC_DIR"
SEGMENT="$SEGMENT"

# Encoders push to rtmp://<server>:RTMP_PORT/APP/<stream key>.
# The stream key becomes the HLS name, the recording name and the bucket folder.
APP="$APP"
# Space-separated IPs/CIDRs allowed to publish (default: local network only).
# "all" = anyone who can reach the port.
ALLOW_PUBLISH="$ALLOW_PUBLISH"
# who may open http://<server>:HTTP_PORT/stat
STAT_ALLOW="$STAT_ALLOW"

# Upload (replaces the svs service). Each finished MP4 goes to
#   REMOTE/REMOTE_PREFIX/<camera>/<YYYY-MM-DD>/<camera>-<unix>_<DDMMYYYY>_<HHMMSS>.mp4
# REMOTE = rclone remote + bucket, e.g. "gcs:my-bucket". Empty = no upload,
# MP4s stay in REC_DIR/outbox for your own uploader.
REMOTE="$REMOTE"
REMOTE_PREFIX="$REMOTE_PREFIX"
RCLONE_FLAGS="$RCLONE_FLAGS"
# Backend notified after each upload: POST LENS_URL/api/camera/archive/<camera>
#   {"file_name": "...mp4", "dateTime": "<unix>", "provider": "PROVIDER"}
# Empty = no API call.
LENS_URL="$LENS_URL"
PROVIDER="$PROVIDER"

# on/off switches (also: sudo streamer recording|upload|lens on|off)
#   RECORDING off: nginx stops writing recordings (live HLS keeps working)
#   UPLOAD off:    MP4s wait in REC_DIR/outbox until it is switched on again
#   LENS off:      upload continues, the backend is not called
RECORDING="$RECORDING"
UPLOAD="$UPLOAD"
LENS="$LENS"
# delete files in outbox/failed older than N days (0 = never)
RETENTION_DAYS="$RETENTION_DAYS"

# keep apt from upgrading nginx under the module (use 'streamer upgrade-nginx')
HOLD_NGINX="$HOLD_NGINX"
EOF
    chmod 644 "$CONF"
}

nginx_version() { nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }

nginx_user() {
    local u
    u=$(awk '/^[[:space:]]*user[[:space:]]/ {gsub(";",""); print $2; exit}' "$NGINX_CONF" 2>/dev/null || true)
    if [ -z "$u" ]; then
        id www-data >/dev/null 2>&1 && u=www-data || u=nginx
    fi
    echo "$u"
}

modules_path() {
    local p
    p=$(nginx -V 2>&1 | grep -oP -- '--modules-path=\K\S+' || true)
    echo "${p:-/usr/lib/nginx/modules}"
}

nginx_pkgs_installed() {
    dpkg-query -W -f='${Package} ${Status}\n' 'nginx*' 2>/dev/null \
        | awk '/install ok installed/ {print $1}' \
        | grep -E '^nginx(-common|-core|-full|-light|-extras)?$' || true
}

# ------------------------------------------------------------- dependencies
# nginx -t / apt's nginx start fail if a log/pid/temp directory named in the
# config does not exist (e.g. a relative "logs/error.log" -> <prefix>/logs).
# Create the directories nginx complains about; never touches /etc.
fix_missing_dirs() {
    command -v nginx >/dev/null || return 0
    local i out p
    for i in 1 2 3 4 5 6; do
        out=$(nginx -t 2>&1) || true
        p=$(printf '%s\n' "$out" | sed -n 's/.*\(open\|mkdir\)() "\([^"]*\)" failed (2: No such file or directory).*/\2/p' | head -1)
        [ -n "$p" ] || return 0
        case "$p" in /etc/*|*.conf) return 0 ;; esac
        log "creating missing directory $(dirname "$p") (needed by nginx)"
        mkdir -p "$(dirname "$p")"
    done
}

install_packages() {
    log "installing packages"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    if ! command -v nginx >/dev/null; then
        log "nginx not installed: installing it from apt"
        mkdir -p /usr/share/nginx/logs /var/log/nginx
        if ! apt-get install -y -qq nginx >/dev/null; then
            warn "nginx package did not configure cleanly; fixing missing directories and retrying"
            fix_missing_dirs
            dpkg --configure -a
        fi
    elif ! dpkg -S "$(readlink -f "$(command -v nginx)")" >/dev/null 2>&1; then
        die "$(command -v nginx) is not from an apt package (self-built nginx?). This script
       configures the apt nginx (/etc/nginx, systemd 'nginx'). Remove the other nginx
       from PATH or stop it, then run again."
    fi
    apt-get install -y -qq build-essential git curl ca-certificates xz-utils \
        libpcre2-dev zlib1g-dev libssl-dev psmisc rclone >/dev/null || \
    apt-get install -y -qq build-essential git curl ca-certificates xz-utils \
        libpcre2-dev zlib1g-dev libssl-dev psmisc >/dev/null
    # nginx < 1.21.5 only knows the old PCRE library
    if dpkg --compare-versions "$(nginx_version)" lt 1.21.5; then
        apt-get install -y -qq libpcre3-dev >/dev/null
    fi
    # the stock module would clash with ours ("already loaded")
    if dpkg -s libnginx-mod-rtmp >/dev/null 2>&1; then
        log "removing distro libnginx-mod-rtmp (no H.265 support)"
        apt-mark unhold libnginx-mod-rtmp >/dev/null 2>&1 || true
        apt-get remove -y -qq libnginx-mod-rtmp >/dev/null
    fi
}

ffmpeg_version_ok() {   # $1 = ffmpeg binary
    local v
    v=$("$1" -version 2>/dev/null | head -1 | grep -oE 'version n?[0-9]+\.[0-9]+' | grep -oE '[0-9]+\.[0-9]+' || true)
    [ -z "$v" ] && return 0              # git/nightly build: assume new
    dpkg --compare-versions "$v" ge 6.1
}

# H.265 over RTMP needs ffmpeg >= 6.1
install_ffmpeg() {
    if command -v ffmpeg >/dev/null && ffmpeg_version_ok "$(command -v ffmpeg)"; then
        log "ffmpeg OK: $(ffmpeg -version | head -1)"
        return
    fi
    local cand
    cand=$(apt-cache policy ffmpeg 2>/dev/null | awk '/Candidate:/ {print $2}' | sed 's/^[0-9]*://')
    if [ -n "$cand" ] && [ "$cand" != "(none)" ] && dpkg --compare-versions "$cand" ge 6.1; then
        log "installing ffmpeg $cand from apt"
        apt-get install -y -qq ffmpeg >/dev/null
    else
        local arch tmp
        arch=$(dpkg --print-architecture)
        case "$arch" in amd64|arm64|armhf) ;; *) die "no static ffmpeg for $arch; install ffmpeg >= 6.1 manually" ;; esac
        log "apt ffmpeg is too old (${cand:-none}); installing static ffmpeg for $arch to /usr/local/bin"
        tmp=$(mktemp -d)
        curl -fsSL -o "$tmp/ff.tar.xz" "https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-${arch}-static.tar.xz"
        tar xf "$tmp/ff.tar.xz" -C "$tmp"
        install -m 755 "$tmp"/ffmpeg-*-static/ffmpeg "$tmp"/ffmpeg-*-static/ffprobe /usr/local/bin/
        rm -rf "$tmp"
        hash -r
    fi
    ffmpeg_version_ok "$(command -v ffmpeg)" || die "ffmpeg is still < 6.1"
    log "ffmpeg: $(ffmpeg -version | head -1)"
}

# --------------------------------------------------------------- the module
resolve_module_src() {
    local here
    here=$(dirname "$(dirname "$(script_path)")")
    if [ -n "${OPT_SRC:-}" ]; then
        MODULE_SRC=$(readlink -f "$OPT_SRC")
    elif [ -n "$MODULE_SRC" ] && [ -f "$MODULE_SRC/ngx_rtmp.c" ]; then
        :
    elif [ -f "$here/ngx_rtmp.c" ]; then
        MODULE_SRC=$here                          # script runs from a repo clone
    else
        MODULE_SRC=$OPT/src/nginx-rtmp-module
        if [ ! -d "$MODULE_SRC/.git" ]; then
            log "cloning $REPO ($BRANCH)"
            mkdir -p "$OPT/src"
            git clone -q -b "$BRANCH" "$REPO" "$MODULE_SRC"
        fi
    fi
    [ -f "$MODULE_SRC/ngx_rtmp.c" ] || die "module source not found in $MODULE_SRC"
    log "module source: $MODULE_SRC"
}

pull_module_src() {
    [ -d "$MODULE_SRC/.git" ] || { warn "$MODULE_SRC is not a git clone, nothing to pull"; return; }
    local owner
    owner=$(stat -c %U "$MODULE_SRC")
    log "git pull in $MODULE_SRC (as $owner)"
    if [ "$owner" = root ]; then
        git -C "$MODULE_SRC" pull --ff-only
    else
        sudo -u "$owner" git -C "$MODULE_SRC" pull --ff-only
    fi
}

build_module() {
    local ver src build args moddir so
    ver=$(nginx_version)
    [ -n "$ver" ] || die "nginx not found"
    build=$OPT/build
    src=$build/nginx-$ver
    mkdir -p "$build"

    if [ ! -f "$src/configure" ]; then
        log "downloading nginx $ver source (headers only, nginx itself stays the apt one)"
        curl -fsSL -o "$build/nginx-$ver.tar.gz" "https://nginx.org/download/nginx-$ver.tar.gz"
        tar xzf "$build/nginx-$ver.tar.gz" -C "$build"
    fi

    log "building $MOD_NAME for nginx $ver ($(dpkg --print-architecture))"
    (
        cd "$src"
        if nginx -V 2>&1 | grep -q -- --with-compat; then
            ./configure --with-compat --add-dynamic-module="$MODULE_SRC" > "$build/configure.log" 2>&1
        else
            warn "nginx lacks --with-compat; using its exact configure arguments"
            args=$(nginx -V 2>&1 | sed -n 's/^configure arguments: //p')
            eval ./configure "$args" --add-dynamic-module="$MODULE_SRC" > "$build/configure.log" 2>&1
        fi || { tail -20 "$build/configure.log"; exit 1; }
        make -j"$(nproc)" modules > "$build/make.log" 2>&1 || { tail -30 "$build/make.log"; exit 1; }
    ) || die "build failed (logs in $build)"

    moddir=$(modules_path)
    so=$moddir/$MOD_NAME
    mkdir -p "$moddir"
    [ -f "$so" ] && cp -p "$so" "$so.bak"
    install -m 644 "$src/objs/$MOD_NAME" "$so"
    echo "$ver" > "$OPT/module-built-for"
    log "installed $so"
}

enable_module() {
    local so line
    so="$(modules_path)/$MOD_NAME"
    line="load_module $so;"
    if [ -d /etc/nginx/modules-enabled ] && grep -q 'modules-enabled' "$NGINX_CONF"; then
        echo "$line" > /etc/nginx/modules-enabled/50-mod-streamer-rtmp.conf
    elif ! grep -qF "$line" "$NGINX_CONF"; then
        sed -i "1i $line" "$NGINX_CONF"          # nginx.org packages: top of nginx.conf
    fi
}

# ------------------------------------------------------------ nginx config
render_rtmp_conf() {
    local ip
    cat <<EOF
# generated by streamer - edit /etc/streamer/streamer.conf and run 'streamer apply'
rtmp {
    server {
        listen $RTMP_PORT;
        chunk_size 4096;
        max_message 16M;                 # big H.264 keyframes (default 1M drops the publisher)

        application $APP {
            live on;
            wait_key on;                 # players start on a keyframe
            meta copy;
EOF
    if [[ " $ALLOW_PUBLISH " == *" all "* ]]; then
        echo "            allow publish all;"
    else
        for ip in $ALLOW_PUBLISH; do echo "            allow publish $ip;"; done
        echo "            deny publish all;"
    fi
    cat <<EOF
            allow play all;

            hls on;
            hls_path $HLS_DIR;
            hls_fragment $HLS_FRAGMENT;
            hls_playlist_length $HLS_PLAYLIST;

            record $( [ "$RECORDING" = off ] && echo off || echo all );                  # all = audio + video (RECORDING switch)
            record_path $REC_DIR/live;
            record_interval $SEGMENT;    # new file every $SEGMENT, cut on a keyframe
            record_unique on;            # <camera>-<unix time>...
            record_suffix _%d%m%Y_%H%M%S.flv;   # ..._<DDMMYYYY>_<HHMMSS>.flv (same names as svs used)

            # your own directives (on_publish, exec, push, ...): put *.conf files in
            # $CONF_DIR/rtmp-app.d/ - they survive 'streamer apply'
            include $CONF_DIR/rtmp-app.d/*.conf;
        }
    }
}
EOF
}

render_http_conf() {
    local ip
    cat <<EOF
# generated by streamer - edit /etc/streamer/streamer.conf and run 'streamer apply'
server {
    # default_server + server_name _ : answer for the IP *and* any hostname
    # (pi.local, raspberrypi, ...); [::] so names resolving to IPv6 work too
    listen $HTTP_PORT default_server;
$( [ -f /proc/net/if_inet6 ] && echo "    listen [::]:$HTTP_PORT default_server;" )
    server_name _;

    location /hls/ {
        alias $HLS_DIR/;
        types { application/vnd.apple.mpegurl m3u8; video/mp2t ts; }
        add_header Cache-Control no-cache;
        add_header Access-Control-Allow-Origin *;
    }

    location = /stat {
        rtmp_stat all;
EOF
    for ip in $STAT_ALLOW; do echo "        allow $ip;"; done
    cat <<EOF
        deny all;
    }
}
EOF
}

http_conf_path() {
    if [ -d /etc/nginx/sites-enabled ] && grep -q 'sites-enabled' "$NGINX_CONF"; then
        echo /etc/nginx/sites-available/stream
    else
        echo /etc/nginx/conf.d/stream.conf
    fi
}

# Refuse to install next to another RTMP setup (two rtmp{} blocks, a second
# load_module, or another server on our HTTP port would break nginx).
preflight_nginx() {
    local dump hits
    fix_missing_dirs
    dump=$(nginx -T 2>/dev/null) || return 0      # invalid config: nginx -t reports it later
    hits=$(printf '%s\n' "$dump" | awk -v ours="$RTMP_CONF" -v port="$HTTP_PORT" '
        /^# configuration file / { f = $4; sub(/:$/, "", f); n = split(f, a, "/"); base = a[n]; next }
        f != ours && /^[[:space:]]*rtmp[[:space:]]*\{/ { print "  rtmp {} block       in " f }
        base != "50-mod-streamer-rtmp.conf" && /^[[:space:]]*load_module[^;]*ngx_rtmp_module/ {
            print "  load_module (rtmp)  in " f }
        base != "stream" && base != "stream.conf" && base != "streamer" && base != "streamer.conf" && f != ours && $0 ~ "^[[:space:]]*listen[[:space:]]+([^;]*:)?" port "([[:space:];]|$)" {
            print "  listen " port "         in " f }
    ' | sort -u)
    [ -z "$hits" ] && return 0
    printf '\033[1;31merror:\033[0m this nginx already has an RTMP/streaming setup that would clash:\n%s\n' "$hits" >&2
    cat >&2 <<EOF

  Move it out of the way first (back up, then remove/disable those parts), e.g. for
  the setup from APT-NGINX-RTSP-HLS.md:
      sudo cp -a /etc/nginx /etc/nginx.bak-\$(date +%F)
      sudo rm -f /etc/nginx/modules-enabled/50-mod-rtmp.conf
      sudo sed -i '\#include /etc/nginx/rtmp.conf;#d' /etc/nginx/nginx.conf
  Settings you want to keep (app name, publish IPs, paths) -> streamer.conf options;
  extra directives (on_publish, exec_*, push) -> $CONF_DIR/rtmp-app.d/custom.conf
  Then run the install again.  (docs/STREAMER-INSTALL.md section 3.1)
EOF
    exit 1
}

write_nginx_conf() {
    local user http
    user=$(nginx_user)
    mkdir -p "$CONF_DIR/rtmp-app.d"
    mkdir -p "$HLS_DIR" "$REC_DIR/live" "$REC_DIR/outbox" "$REC_DIR/failed"
    chown "$user:$user" "$HLS_DIR" "$REC_DIR/live"

    render_rtmp_conf > "$RTMP_CONF"
    grep -qF "include $RTMP_CONF;" "$NGINX_CONF" || \
        printf '\n# streamer: rtmp{} must be at top level\ninclude %s;\n' "$RTMP_CONF" >> "$NGINX_CONF"

    http=$(http_conf_path)
    # keep a copy of a hand-written file with the same name (e.g. the manual guide's "stream")
    if [ -f "$http" ] && ! grep -q '^# generated by streamer' "$http"; then
        cp -a "$http" "$http.bak-$(date +%F-%H%M%S)"
        warn "existing $http backed up to $http.bak-*"
    fi
    render_http_conf > "$http"
    [ "$http" = /etc/nginx/sites-available/stream ] && \
        ln -sf "$http" /etc/nginx/sites-enabled/stream
    # old name used by earlier versions of this script
    rm -f /etc/nginx/sites-enabled/streamer /etc/nginx/sites-available/streamer /etc/nginx/conf.d/streamer.conf
    [ -f "$CONF_DIR/rtmp-app.d/README" ] || cat > "$CONF_DIR/rtmp-app.d/README" <<EOF
Files named *.conf here are included inside "application $APP { }" of the
generated RTMP config ($RTMP_CONF). Use them for extra nginx-rtmp
directives (on_publish, exec_push, push, ...). They survive 'streamer apply'.
After editing: sudo streamer reload
EOF
    return 0
}

nginx_test_restart() {
    fix_missing_dirs
    if ! nginx -t 2>/tmp/streamer-nginx-t.log; then
        cat /tmp/streamer-nginx-t.log >&2
        local so
        so="$(modules_path)/$MOD_NAME"
        if [ -f "$so.bak" ] && grep -q "$MOD_NAME" /tmp/streamer-nginx-t.log; then
            warn "restoring previous module"
            mv "$so.bak" "$so"
        fi
        die "nginx -t failed"
    fi
    systemctl enable -q nginx
    systemctl restart nginx
    log "nginx restarted"
}

# ------------------------------------------------- helper scripts + systemd
write_helpers() {
    mkdir -p "$OPT/bin"

    cat > "$OPT/bin/relay" <<'EOF'
#!/bin/bash
# RTSP camera -> RTMP (nginx). Video is copied, never re-encoded.
set -eu
: "${CAMERA:?}" "${RTSP_URL:?}" "${RTMP_PORT:=1935}"
M=(-map 0:v:0 -map '0:a:0?')
case "${AUDIO:-aac}" in
    aac)  A=(-c:a aac -b:a 64k -ar 44100) ;;   # G.711 etc. -> AAC (HLS needs AAC/MP3)
    copy) A=(-c:a copy) ;;                     # camera already sends AAC
    none) A=(-an); M=(-map 0:v:0) ;;
    *)    echo "AUDIO must be aac|copy|none" >&2; exit 2 ;;
esac
exec ffmpeg -nostdin -hide_banner -loglevel warning \
    -rtsp_transport "${RTSP_TRANSPORT:-tcp}" -timeout 10000000 -i "$RTSP_URL" \
    "${M[@]}" -c:v copy "${A[@]}" \
    -f flv "rtmp://127.0.0.1:${RTMP_PORT}/${APP:-lens}/${CAMERA}"
EOF

    cat > "$OPT/bin/process-recordings" <<'EOF'
#!/bin/bash
# Finished FLV chunks -> MP4 (copy, no re-encode) -> outbox -> rclone (optional).
set -u
REC_DIR=${REC_DIR:-/var/rec}
LIVE=$REC_DIR/live
OUTBOX=$REC_DIR/outbox
FAILED=$REC_DIR/failed
mkdir -p "$OUTBOX" "$FAILED"
shopt -s nullglob

for f in "$LIVE"/*.flv; do
    # nginx keeps a recording open until the chunk is cut or the stream stops
    fuser -s "$f" 2>/dev/null && continue
    [ -n "$(find "$f" -mmin -1)" ] && continue          # written in the last minute

    if [ "$(stat -c %s "$f")" -lt 4096 ]; then          # header only (failed publish)
        rm -f "$f"; continue
    fi

    base=$(basename "$f" .flv)                  # cam1-1764756900_03122026_101500
    if [[ $base =~ ^(.+)-[0-9]+_[0-9]{8}_[0-9]{6}$ ]]; then
        cam=${BASH_REMATCH[1]}
    else
        cam=${base%%-*}
    fi
    mkdir -p "$OUTBOX/$cam"
    dest=$OUTBOX/$cam/$base.mp4

    codec=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name \
            -of csv=p=0 "$f" 2>/dev/null | head -1)
    tag=()
    [ "$codec" = hevc ] && tag=(-tag:v hvc1)            # 'hvc1' = playable on Apple devices

    if ffmpeg -nostdin -v error -y -i "$f" -map 0 -c copy "${tag[@]}" \
              -avoid_negative_ts make_zero -movflags +faststart -f mp4 "$dest.part" \
       && [ -s "$dest.part" ]; then
        mv "$dest.part" "$dest"
        rm -f "$f"
        echo "ready: $dest (${codec:-no video})"
    else
        rm -f "$dest.part"
        mv "$f" "$FAILED/"
        echo "remux failed, kept original: $FAILED/$(basename "$f")" >&2
    fi
done

# ---- upload + backend update (replaces the svs service) ------------------
#  bucket:  REMOTE/REMOTE_PREFIX/<camera>/<YYYY-MM-DD>/<file>.mp4
#  backend: POST LENS_URL/api/camera/archive/<camera>
#           {"file_name": "<file>.mp4", "dateTime": "<unix>", "provider": "PROVIDER"}
#  Same delete rule as svs: once the upload succeeds the local file is deleted,
#  whether or not the backend call worked. A failed backend call is logged to
#  the journal and to REC_DIR/lens-failed.log (one JSON line, to replay later).
#  A failed upload keeps the file; it is retried next run.
if [ -n "${REMOTE:-}" ] && [ "${UPLOAD:-on}" = on ]; then
    for f in "$OUTBOX"/*/*.mp4; do
        name=$(basename "$f")
        base=${name%.mp4}
        cam=$(basename "$(dirname "$f")")
        if [[ $base =~ -([0-9]+)_([0-9]{2})([0-9]{2})([0-9]{4})_[0-9]{6}$ ]]; then
            unix=${BASH_REMATCH[1]}
            day="${BASH_REMATCH[4]}-${BASH_REMATCH[3]}-${BASH_REMATCH[2]}"
        else                                    # unexpected name: use file time
            unix=$(stat -c %Y "$f")
            day=$(date -d "@$unix" +%F)
        fi
        key="${REMOTE_PREFIX:+$REMOTE_PREFIX/}$cam/$day/$name"

        # shellcheck disable=SC2086
        if ! rclone copyto --no-check-dest "$f" "$REMOTE/$key" ${RCLONE_FLAGS:-}; then
            echo "upload failed: $name (kept, retry next run)" >&2
            continue
        fi
        echo "uploaded: $REMOTE/$key"

        if [ -n "${LENS_URL:-}" ] && [ "${LENS:-on}" = on ]; then
            url="${LENS_URL%/}/api/camera/archive/$cam"
            body=$(printf '{"file_name":"%s","dateTime":"%s","provider":"%s"}' \
                   "$name" "$unix" "${PROVIDER:-gcp}")
            if out=$(curl -sS -f -m 20 -X POST \
                        -H 'Content-Type: application/json' -H 'Accept: application/json' \
                        -d "$body" "$url" 2>&1); then
                echo "backend updated: $cam/$name"
            else
                echo "backend update failed: $name: $out" >&2
                printf '%s\t%s\t%s\n' "$(date -Is)" "$url" "$body" >> "$REC_DIR/lens-failed.log"
            fi
        fi
        rm -f "$f"
    done
    find "$OUTBOX" -mindepth 1 -type d -empty -delete 2>/dev/null
fi

if [ "${RETENTION_DAYS:-0}" -gt 0 ] 2>/dev/null; then
    find "$OUTBOX" "$FAILED" -type f -mtime +"$RETENTION_DAYS" -print -delete \
        | sed 's/^/expired: /'
fi
exit 0
EOF
    chmod 755 "$OPT/bin/relay" "$OPT/bin/process-recordings"

    cat > "$UNIT_DIR/streamer-relay@.service" <<EOF
[Unit]
Description=streamer: RTSP relay for camera %i
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Environment=CAMERA=%i
Environment=PATH=/usr/local/bin:/usr/bin:/bin
EnvironmentFile=$CONF
EnvironmentFile=$CAM_DIR/%i.env
ExecStart=$OPT/bin/relay
Restart=always
RestartSec=5
DynamicUser=yes

[Install]
WantedBy=multi-user.target
EOF

    cat > "$UNIT_DIR/streamer-recordings.service" <<EOF
[Unit]
Description=streamer: convert finished recordings to MP4 and upload

[Service]
Type=oneshot
Environment=PATH=/usr/local/bin:/usr/bin:/bin
Environment=RCLONE_CONFIG=$RCLONE_CONFIG
Environment=RCLONE_GCS_NO_CHECK_BUCKET=true
EnvironmentFile=$CONF
ExecStart=$OPT/bin/process-recordings
Nice=10
IOSchedulingClass=idle
EOF

    cat > "$UNIT_DIR/streamer-recordings.timer" <<EOF
[Unit]
Description=streamer: process recordings every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable -q --now streamer-recordings.timer
}

hold_nginx() {
    local pkgs
    pkgs=$(nginx_pkgs_installed | tr '\n' ' ')
    [ -n "$pkgs" ] || return 0
    if [ "$HOLD_NGINX" = yes ]; then
        # shellcheck disable=SC2086
        apt-mark hold $pkgs >/dev/null && log "apt-mark hold: $pkgs"
    fi
}

install_self() {
    if [ "$(script_path)" != "$SELF_DST" ]; then
        install -m 755 "$(script_path)" "$SELF_DST"
    fi
}

cameras() { { find "$CAM_DIR" -maxdepth 1 -name '*.env' -printf '%f\n' 2>/dev/null || true; } | sed 's/\.env$//' | sort; }

server_ip() { hostname -I 2>/dev/null | awk '{print $1}'; }

# ------------------------------------------------------------------ commands
cmd_install() {
    need_root
    command -v apt-get >/dev/null || die "this script needs a Debian/Ubuntu system (apt)"
    command -v systemctl >/dev/null || die "this script needs systemd"
    load_conf
    while [ $# -gt 0 ]; do
        case "$1" in
            --src)           OPT_SRC=$2; shift ;;
            --repo)          REPO=$2; MODULE_SRC=""; shift ;;
            --branch)        BRANCH=$2; shift ;;
            --rtmp-port)     RTMP_PORT=$2; shift ;;
            --http-port)     HTTP_PORT=$2; shift ;;
            --hls-dir)       HLS_DIR=$2; shift ;;
            --rec-dir)       REC_DIR=$2; shift ;;
            --segment)       SEGMENT=$2; shift ;;
            --allow-publish) ALLOW_PUBLISH=$2; [ "$2" = all ] || ALLOW_PUBLISH="127.0.0.1 $2"; shift ;;
            --app)           APP=$2; shift ;;
            --remote)        REMOTE=$2; shift ;;
            --remote-prefix) REMOTE_PREFIX=$2; shift ;;
            --lens-url)      LENS_URL=$2; shift ;;
            --retention-days) RETENTION_DAYS=$2; shift ;;
            --no-hold)       HOLD_NGINX=no ;;
            *) die "unknown option $1 (see: streamer help)" ;;
        esac
        shift
    done

    install_packages
    preflight_nginx
    resolve_module_src
    save_conf
    build_module
    enable_module
    install_ffmpeg
    write_nginx_conf
    write_helpers
    install_self
    hold_nginx
    nginx_test_restart

    local c
    for c in $(cameras); do systemctl restart "streamer-relay@$c"; done

    cat <<EOF

$(log "done")
  Push:   rtmp://$(server_ip):$RTMP_PORT/$APP/<stream key>   (allowed from: $ALLOW_PUBLISH)
  Watch:  http://$(server_ip):$HTTP_PORT/hls/<stream key>.m3u8   (VLC / ffplay)
  Stats:  http://$(server_ip):$HTTP_PORT/stat
  Files:  $REC_DIR/outbox/<stream key>/*.mp4   (every $SEGMENT)
  Upload: ${REMOTE:-not set - 'sudo streamer set-gcs KEY.json BUCKET'}
  Lens:   ${LENS_URL:-not set - 'sudo streamer set-lens http://BACKEND/'}
EOF
}

cmd_add_camera() {
    need_root; load_conf
    local name=${1:-} url=${2:-} audio=aac transport=tcp
    [ -n "$name" ] && [ -n "$url" ] || die "usage: streamer add-camera NAME RTSP_URL [--audio aac|copy|none] [--udp]"
    shift 2
    while [ $# -gt 0 ]; do
        case "$1" in
            --audio) audio=$2; shift ;;
            --udp)   transport=udp ;;
            *) die "unknown option $1" ;;
        esac
        shift
    done
    [[ $name =~ ^[A-Za-z0-9_-]+$ ]] || die "camera name: letters, digits, _ and - only"
    [[ $url == rtsp://* || $url == rtsps://* ]] || die "URL must start with rtsp://"
    [[ $url != *\'* ]] || die "URL must not contain a single quote"
    case "$audio" in aac|copy|none) ;; *) die "--audio must be aac, copy or none" ;; esac

    mkdir -p "$CAM_DIR"; chmod 700 "$CAM_DIR"
    umask 077
    cat > "$CAM_DIR/$name.env" <<EOF
RTSP_URL='$url'
AUDIO=$audio
RTSP_TRANSPORT=$transport
EOF
    systemctl enable -q "streamer-relay@$name"
    systemctl restart "streamer-relay@$name"
    log "camera $name started"
    echo "  HLS:  http://$(server_ip):$HTTP_PORT/hls/$name.m3u8  (first segments after ~${HLS_FRAGMENT})"
    echo "  log:  sudo streamer logs $name"
}

cmd_remove_camera() {
    need_root
    local name=${1:?usage: streamer remove-camera NAME}
    systemctl disable -q --now "streamer-relay@$name" 2>/dev/null || true
    rm -f "$CAM_DIR/$name.env"
    log "camera $name removed (its recordings are kept)"
}

cmd_list() {
    local c
    printf '%-14s %-10s %s\n' CAMERA RELAY SOURCE
    for c in $(cameras); do
        printf '%-14s %-10s %s\n' "$c" "$(systemctl is-active "streamer-relay@$c" 2>/dev/null || true)" \
            "$(sed -n "s/^RTSP_URL='\(.*\)'$/\1/p" "$CAM_DIR/$c.env" 2>/dev/null | sed -E 's#(rtsps?://)[^@/]*@#\1***@#')"
    done
}

cmd_status() {
    set +e +o pipefail
    load_conf
    echo "nginx:            $(systemctl is-active nginx) (version $(nginx_version), module built for $(cat $OPT/module-built-for 2>/dev/null || echo '?'))"
    echo "recordings timer: $(systemctl is-active streamer-recordings.timer)"
    echo "recording:        $RECORDING  (every $SEGMENT)"
    echo "upload:           $UPLOAD  -> ${REMOTE:-<no remote set>}${REMOTE:+/${REMOTE_PREFIX:+$REMOTE_PREFIX/}<camera>/<date>/}"
    echo "backend (Lens):   $LENS  -> ${LENS_URL:-<no URL set>}"
    echo "backend failures: $(wc -l < "$REC_DIR/lens-failed.log" 2>/dev/null || echo 0) (see $REC_DIR/lens-failed.log)"
    echo
    cmd_list
    echo
    local stat
    stat=$(curl -s --max-time 3 "http://127.0.0.1:$HTTP_PORT/stat" || true)
    if [ -n "$stat" ]; then
        echo "live streams (from /stat):"
        echo "$stat" | tr -d '\n' | sed 's#<stream>#\n<stream>#g' | grep '^<stream>' | while read -r s; do
            n=$(echo "$s" | grep -oP '<name>\K[^<]+' | head -1)
            c=$(echo "$s" | grep -oP '<video>.*?<codec>\K[^<]+' | head -1)
            w=$(echo "$s" | grep -oP '<width>\K[0-9]+' | head -1)
            h=$(echo "$s" | grep -oP '<height>\K[0-9]+' | head -1)
            b=$(echo "$s" | grep -oP '<bw_video>\K[0-9]+' | head -1)
            printf '  %-12s %-5s %sx%s  %s kbit/s\n' "$n" "${c:--}" "${w:-?}" "${h:-?}" "$(( ${b:-0} / 1000 ))"
        done
    fi
    echo
    echo "recording now:    $(find "$REC_DIR/live" -name '*.flv' 2>/dev/null | wc -l) file(s) in $REC_DIR/live"
    echo "waiting upload:   $(find "$REC_DIR/outbox" -name '*.mp4' 2>/dev/null | wc -l) file(s) in $REC_DIR/outbox"
    echo "failed remux:     $(find "$REC_DIR/failed" -type f 2>/dev/null | wc -l) file(s) in $REC_DIR/failed"
    echo "disk free:        $(df -h --output=avail "$REC_DIR" 2>/dev/null | tail -1 | tr -d ' ')"
}

cmd_logs() {
    case "${1:-}" in
        ""|nginx)   exec tail -f /var/log/nginx/error.log ;;
        recordings) exec journalctl -u streamer-recordings -f ;;
        *)          exec journalctl -u "streamer-relay@$1" -f ;;
    esac
}

cmd_apply() {
    need_root; load_conf
    preflight_nginx
    save_conf
    write_nginx_conf
    write_helpers
    nginx_test_restart
    local c
    for c in $(cameras); do systemctl restart "streamer-relay@$c"; done
    log "applied"
}

# reload: new nginx config for new connections, running streams continue
cmd_reload() {
    need_root
    nginx -t || die "nginx -t failed, nothing reloaded"
    systemctl reload nginx
    log "nginx reloaded (streams already publishing keep the old settings until they reconnect)"
}

# restart: everything, now (publishers are disconnected for a moment)
cmd_restart() {
    need_root; load_conf
    nginx -t || die "nginx -t failed, nothing restarted"
    systemctl restart nginx
    systemctl restart streamer-recordings.timer
    local c; for c in $(cameras); do systemctl restart "streamer-relay@$c"; done
    log "restarted nginx + recordings timer (encoders reconnect on their own if set to)"
}

cmd_set_remote() {
    need_root; load_conf
    REMOTE=${1?usage: streamer set-remote REMOTE:bucket   (empty string to disable)}
    save_conf
    if [ -n "$REMOTE" ]; then
        gcs_test
    fi
}

# GCS in one step: key file -> /etc/streamer/gcs-key.json, rclone remote "gcs"
# in /etc/streamer/rclone.conf, REMOTE="gcs:BUCKET". Nothing goes into git.
cmd_set_gcs() {
    need_root; load_conf
    local key=${1:-} bucket=${2:-}
    [ -n "$key" ] && [ -n "$bucket" ] || die "usage: streamer set-gcs /path/to/service-account.json BUCKET"
    [ -f "$key" ] || die "key file not found: $key"
    grep -q '"type": *"service_account"' "$key" || warn "$key does not look like a service-account key"
    mkdir -p "$CONF_DIR"
    install -m 600 -o root -g root "$key" "$GCS_KEY"
    rclone config delete gcs >/dev/null 2>&1 || true
    rclone config create gcs "google cloud storage" \
        service_account_file "$GCS_KEY" bucket_policy_only true --non-interactive >/dev/null 2>&1 \
    || rclone config create gcs "google cloud storage" \
        service_account_file "$GCS_KEY" bucket_policy_only true </dev/null >/dev/null
    chmod 600 "$RCLONE_CONFIG"
    REMOTE="gcs:$bucket"
    save_conf
    log "key installed to $GCS_KEY, rclone remote 'gcs' in $RCLONE_CONFIG"
    gcs_test
    echo "  You can now delete the original key file: rm $key"
}

# Test what the recordings job really does: upload one small object (and remove
# it again if allowed). Prints rclone's own error and a hint when it fails.
gcs_test() {
    local tmp out sa obj="${REMOTE_PREFIX:+$REMOTE_PREFIX/}.streamer-write-test"
    tmp=$(mktemp); echo "streamer upload test $(date -u +%FT%TZ)" > "$tmp"
    sa=$(sed -n 's/.*"client_email": *"\([^"]*\)".*/\1/p' "$GCS_KEY" 2>/dev/null)
    if out=$(rclone copyto --no-check-dest "$tmp" "$REMOTE/$obj" 2>&1); then
        log "upload test OK: wrote $REMOTE/$obj as ${sa:-service account}  (uploads: $UPLOAD)"
        rclone deletefile "$REMOTE/$obj" >/dev/null 2>&1 \
            || echo "  (could not delete the test object - fine with Object Creator; remove it by hand)"
        rclone lsf --max-depth 1 "$REMOTE" >/dev/null 2>&1 \
            || echo "  note: listing is not allowed (no Object Viewer) - not needed for uploads"
    else
        warn "upload test FAILED for $REMOTE as ${sa:-?}. rclone said:"
        printf '%s\n' "$out" | grep -v '^\s*$' | tail -5 | sed 's/^/    /' >&2
        case "$out" in
            *invalid_grant*|*JWT*|*"Invalid JWT"*)
                warn "the key was rejected: check the clock ('timedatectl'; a Pi without network time is"
                warn "often far off) and that the key wasn't deleted in Cloud Console" ;;
            *403*|*Forbidden*|*AccessDenied*|*"does not have"*)
                warn "permission denied: give ${sa:-the service account} 'Storage Object Creator' (or Admin)"
                warn "on bucket '${REMOTE#gcs:}' (bucket > Permissions > Grant access)" ;;
            *404*|*"not exist"*|*notFound*)
                warn "bucket '${REMOTE#gcs:}' not found: use the name only, without gs:// or a path" ;;
            *"no such host"*|*timeout*|*"dial tcp"*)
                warn "no connection to storage.googleapis.com: check DNS / internet / proxy" ;;
        esac
        warn "uploads retry every minute; fix the cause, then run: sudo streamer test-gcs"
    fi
    rm -f "$tmp"
}

cmd_test_gcs() {
    need_root; load_conf
    [ -n "$REMOTE" ] || die "no upload target set: sudo streamer set-gcs KEY.json BUCKET"
    gcs_test
}

# on/off switches
cmd_toggle() {
    need_root; load_conf
    local what=$1 val=${2:-}
    case "$val" in on|off) ;; *) die "usage: streamer $what on|off" ;; esac
    case "$what" in
        recording)
            RECORDING=$val; save_conf
            write_nginx_conf
            nginx -t 2>/dev/null || die "nginx -t failed"
            systemctl reload nginx
            # a running stream keeps its old setting until it reconnects
            local c; for c in $(cameras); do systemctl restart "streamer-relay@$c"; done
            log "recording $val (camera relays reconnected; other publishers apply it on reconnect)" ;;
        upload)
            UPLOAD=$val; save_conf
            [ "$val" = off ] && log "upload off: MP4s wait in $REC_DIR/outbox (deleted after ${RETENTION_DAYS} days if still off)" \
                             || log "upload on: waiting files go out within a minute" ;;
        lens)
            LENS=$val; save_conf
            log "backend calls $val" ;;
    esac
}

cmd_set_lens() {
    need_root; load_conf
    LENS_URL=${1?usage: streamer set-lens http://BACKEND/   (empty string to disable)}
    save_conf
    [ -n "$LENS_URL" ] && log "backend: POST ${LENS_URL%/}/api/camera/archive/<camera> after each upload"
    return 0
}

cmd_rebuild() {
    need_root; load_conf
    [ "${1:-}" = --pull ] && { resolve_module_src; pull_module_src; }
    resolve_module_src
    build_module
    enable_module
    nginx_test_restart
}

cmd_upgrade_nginx() {
    need_root; load_conf
    local pkgs
    pkgs=$(nginx_pkgs_installed | tr '\n' ' ')
    # shellcheck disable=SC2086
    apt-mark unhold $pkgs >/dev/null
    apt-get update -qq
    # nginx restarts with the old module and may fail until the rebuild below
    # shellcheck disable=SC2086
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --only-upgrade $pkgs || true
    resolve_module_src
    build_module
    enable_module
    hold_nginx
    nginx_test_restart
}

cmd_uninstall() {
    need_root; load_conf
    local c pkgs
    for c in $(cameras); do systemctl disable -q --now "streamer-relay@$c" 2>/dev/null || true; done
    systemctl disable -q --now streamer-recordings.timer 2>/dev/null || true
    rm -f "$UNIT_DIR/streamer-relay@.service" "$UNIT_DIR/streamer-recordings.service" "$UNIT_DIR/streamer-recordings.timer"
    systemctl daemon-reload
    rm -f "$RTMP_CONF" /etc/nginx/sites-enabled/streamer /etc/nginx/sites-available/streamer \
          /etc/nginx/conf.d/streamer.conf /etc/nginx/sites-enabled/stream /etc/nginx/sites-available/stream \
          /etc/nginx/conf.d/stream.conf /etc/nginx/modules-enabled/50-mod-streamer-rtmp.conf
    sed -i "\#include $RTMP_CONF;#d; \#^\# streamer: rtmp{} must be at top level#d; \#load_module .*/$MOD_NAME;#d" "$NGINX_CONF"
    rm -f "$(modules_path)/$MOD_NAME" "$(modules_path)/$MOD_NAME.bak"
    pkgs=$(nginx_pkgs_installed | tr '\n' ' ')
    # shellcheck disable=SC2086
    [ -n "$pkgs" ] && apt-mark unhold $pkgs >/dev/null
    nginx -t && systemctl restart nginx
    rm -rf "$OPT" "$SELF_DST"
    if [ "${1:-}" = --purge ]; then
        rm -rf "$CONF_DIR"
        log "removed (settings and camera list deleted; recordings in $REC_DIR kept)"
    else
        log "removed (settings kept in $CONF_DIR, recordings kept in $REC_DIR)"
    fi
}

cmd_render() {   # print generated nginx config (also used for testing)
    load_conf
    echo "### $RTMP_CONF"; render_rtmp_conf
    echo; echo "### $(http_conf_path 2>/dev/null || echo http)"; render_http_conf
}

cmd_help() {
    cat <<'EOF'
streamer: RTMP push (H.264/H.265) -> nginx-rtmp -> HLS + 15-min MP4 recordings -> GCS + backend

  Encoders push to  rtmp://<server>/lens/<stream key>   (any key, no registration)

  sudo ./deploy/streamer.sh install [options]   first install / re-install (run from repo clone)
      --app lens           RTMP application name (rtmp://server/<app>/<key>)
      --allow-publish "IP/CIDR .."  limit who may push (default: all = anyone)
      --segment 15m        recording chunk length          --rec-dir /var/rec
      --http-port 8080     HLS + /stat port                --hls-dir /var/www/stream/hls
      --rtmp-port 1935     RTMP port
      --remote gcs:BUCKET  upload target                   --remote-prefix video-archive
      --lens-url URL       backend to notify after upload  --retention-days 7
      --src DIR | --repo URL --branch B   module source (default: this repo clone)
      --no-hold            don't apt-mark hold nginx

  streamer status                                    what is running, live streams, queues
  sudo streamer logs [nginx|recordings]

  sudo streamer set-gcs KEY.json BUCKET              GCS key + upload target (secrets stay in /etc/streamer)
  sudo streamer test-gcs                             upload a test object, show the real error if any
  sudo streamer set-lens http://BACKEND/             backend URL ("" = no API call)
  sudo streamer recording|upload|lens on|off         switches, take effect immediately

  sudo streamer apply        after editing /etc/streamer/streamer.conf (regenerate config + restart)
  sudo streamer reload       nginx config reload, running streams keep going
  sudo streamer restart      restart nginx + recordings timer (streams reconnect)
  sudo streamer rebuild [--pull]                     rebuild module (--pull: git pull first)
  sudo streamer upgrade-nginx                        apt upgrade nginx + rebuild module
  sudo streamer uninstall [--purge]                  recordings are always kept
  streamer render                                    print the generated nginx config

  optional, only to PULL from RTSP cameras that cannot push RTMP:
  sudo streamer add-camera NAME RTSP_URL [--audio aac|copy|none]  |  remove-camera NAME  |  list
EOF
}

main() {
    local cmd=${1:-help}
    [ $# -gt 0 ] && shift
    case "$cmd" in
        install)        cmd_install "$@" ;;
        add-camera)     cmd_add_camera "$@" ;;
        remove-camera)  cmd_remove_camera "$@" ;;
        list)           cmd_list ;;
        status)         cmd_status ;;
        logs)           cmd_logs "$@" ;;
        apply)          cmd_apply ;;
        reload)         cmd_reload ;;
        restart)        cmd_restart ;;
        set-remote)     cmd_set_remote "$@" ;;
        set-lens)       cmd_set_lens "$@" ;;
        set-gcs)        cmd_set_gcs "$@" ;;
        test-gcs)       cmd_test_gcs ;;
        recording|upload|lens) cmd_toggle "$cmd" "$@" ;;
        rebuild)        cmd_rebuild "$@" ;;
        upgrade-nginx)  cmd_upgrade_nginx ;;
        uninstall)      cmd_uninstall "$@" ;;
        render)         cmd_render ;;
        help|-h|--help)
            cmd_help
            if [ "$cmd" = help ] && [ ! -f "$CONF" ]; then
                printf '\n>>> Nothing installed yet. To install, run:\n    sudo %s install\n' "$0"
            fi ;;
        *) die "unknown command '$cmd' (see: streamer help)" ;;
    esac
}

main "$@"
