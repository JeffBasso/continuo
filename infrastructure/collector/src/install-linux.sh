#!/bin/sh
# The collector on a Proxmox host (any Linux with systemd): status, install or remove. The bootstrap runs it as root
# over its own SSH connection; docs/features/collector.md has the whole picture.
#
#   install-linux.sh status            what is set up, as key=value lines (nothing when it isn't)
#   install-linux.sh install <folder>  from a folder that holds: settings, host.token, host-ca.crt, config/*.yaml,
#                                      kit-otelcol.service
#   install-linux.sh remove
#
# settings holds key=value lines: version url sha256 config configs gates kind files endpoint mark port
# An install that doesn't come up is put back to the one before. No token is printed or put on a command line.
set -eu
umask 077

name=kit-otelcol
opt=/opt/kit/otelcol
etc=/etc/kit/otelcol
lib=/var/lib/$name
unit=/etc/systemd/system/$name.service

die() { echo "$*" >&2; exit 1; }

# get <file> <key>: the value, or nothing
get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

metrics() { curl -s --max-time 5 "http://127.0.0.1:$1/metrics" 2>/dev/null || true; }

# sum <port> <metric> <exporter>: a counter over its lines, 0 without one
sum() {
  metrics "$1" | awk -v m="$2" -v e="exporter=\"$3\"" \
    'index($0, m) == 1 && index($0, e) { n += $NF } END { printf "%d\n", n }'
}

status() {
  [ -f "$etc/installed" ] || return 0
  cat "$etc/installed"
  echo "service=$(systemctl is-active "$name" 2>/dev/null || true)"
  port=$(get "$etc/installed" port)
  echo "sent=$(sum "$port" otelcol_exporter_sent_log_records otlp_http/host)"
  # what waits in the file, also from before a restart: one line is one batch
  echo "refused=$(cat "$lib"/refused/host*.json 2>/dev/null | wc -l)"
  echo "queue=$(sum "$port" otelcol_exporter_queue_size failover/host)"
}

# Up: three answers in a row, so one that starts and then stops doesn't count.
wait_up() {
  ok=0
  i=0
  while [ "$i" -lt 60 ]; do
    case "$(metrics "$1")" in
      *otelcol_process_uptime*) ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0 ;;
      *) ok=0 ;;
    esac
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# The last error it logged, with the lines after it, which have the reason; without one, systemd's last line.
last_error() {
  journalctl -u "$name" -n 60 --no-pager -o cat 2>/dev/null |
    awk 'NF { l = $0 } /^Error:|\terror\t/ { t = $0; next } t != "" && NF && !/^kit-otelcol\.service: |^(Started|Stopped|Starting|Stopping) / { t = t " " $0 } END { print substr(t != "" ? t : l, 1, 400) }'
}

# What the cluster refused is sent again: the collector reads refused/replay-*.json once.
replay() {
  [ -d "$lib/refused" ] || return 0
  find "$lib/refused" -maxdepth 1 -type f -name 'replay-*.json' -mtime +7 -delete
  n=0
  for f in "$lib"/refused/host*.json; do
    [ -s "$f" ] || continue
    n=$((n + 1))
    to=$lib/refused/replay-$(date -u +%Y%m%d%H%M%S)-$n.json
    mv "$f" "$to"
    touch "$to"   # its week to be read starts now
  done
}

# send_record <folder> <endpoint>: one record of the kit's own, straight to the cluster, with the folder's token and
# certificate. Sets id and code (the HTTP status it answered).
send_record() {
  id=$(cat /proc/sys/kernel/random/uuid)
  printf 'Authorization: Bearer %s\n' "$(cat "$1/host.token")" > "$1/header"
  printf '%s' '{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"kit-collector-test"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"'"$(date +%s)"'000000000","body":{"stringValue":"collector.test"},"attributes":[{"key":"kit.test.run","value":{"stringValue":"'"$id"'"}},{"key":"kit.test.kind","value":{"stringValue":"install"}}]}]}]}]}' > "$1/record"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --cacert "$1/host-ca.crt" -H "@$1/header" \
    -H 'Content-Type: application/json' --data-binary "@$1/record" "$2/v1/logs" || true)
}

# The cluster's collector has a new token a minute or two after its Secret, and answers 401 until then. This runs before
# anything here changes, so the collector that runs keeps the token that works. Any other answer is for test_record.
wait_token() {
  i=0
  while send_record "$1" "$2"; [ "$code" = 401 ]; do
    [ "$i" -lt 24 ] || die "the cluster refuses this host's token, also after four minutes ($2 answered 401). Nothing was changed"
    [ "$i" -gt 0 ] || echo "the cluster doesn't know the token yet; asking again for up to four minutes"
    i=$((i + 1))
    sleep 10
  done
}

# The certificate, the token and the address all work from here.
test_record() {
  send_record "$1" "$2"
  [ "$code" = 200 ] || die "the collector runs, but the cluster didn't take its test record from this host ($2 answered $code)"
  echo "the cluster took the test record $id"
}

# The new files in place of the old ones, and the service up with them. Any failure in here is undone by install_it.
put_new() {
  systemctl stop "$name" 2>/dev/null || true
  replay
  chown root:"$name" "$etc/keys"
  chmod 0750 "$etc/keys"
  for f in host.token host-ca.crt; do install -o root -g "$name" -m 0640 "$d/$f" "$etc/keys/$f"; done
  args="--feature-gates=$(get "$s" gates)"
  for f in $(get "$s" configs); do
    [ -f "$etc/config/$config/$f" ] || die "the config file $f wasn't sent"
    args="$args --config=$etc/config/$config/$f"
  done
  {
    echo "KIT_OTELCOL_ARGS=$args"
    echo "KIT_OTEL_DATA=$lib"
    echo "KIT_OTEL_KEYS=$etc/keys"
    echo "KIT_OTEL_METRICS_PORT=$port"
    echo "KIT_OTEL_HOST_KIND=$(get "$s" kind)"
    echo "KIT_OTEL_HOST_ENDPOINT=$endpoint"
    echo "KIT_OTEL_HOST_FILES=$(get "$s" files)"
    echo "GOMEMLIMIT=200MiB"
  } > "$etc/service.env"
  install -o root -g root -m 0644 "$d/kit-otelcol.service" "$unit"
  ln -sfn "$opt/$version" "$opt/current"
  systemctl daemon-reload
  systemctl enable --quiet "$name"
  systemctl start "$name"
  wait_up "$port" || die "it didn't answer on 127.0.0.1:$port within a minute"
}

install_it() {
  d=$1
  s=$d/settings
  version=$(get "$s" version)
  config=$(get "$s" config)
  port=$(get "$s" port)
  endpoint=$(get "$s" endpoint)
  echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "no version in the settings"
  echo "$config" | grep -Eq '^[0-9a-f]{12}$' || die "no config in the settings"
  echo "$port" | grep -Eq '^[0-9]{2,5}$' || die "no port in the settings"
  [ -s "$d/host.token" ] && [ -s "$d/host-ca.crt" ] || die "no token or certificate was sent"
  command -v curl >/dev/null || die "curl isn't on this host"
  [ "$(uname -m)" = x86_64 ] || die "the collector's download is for x86_64, and this host is $(uname -m)"
  wait_token "$d" "$endpoint"

  mkdir -p "$opt" "$etc/config" "$etc/keys"
  chmod 0755 /opt/kit "$opt" /etc/kit "$etc" "$etc/config"
  if [ ! -x "$opt/$version/otelcol-contrib" ]; then
    rm -rf "${opt:?}/$version" "$opt/new"
    mkdir "$opt/new"
    curl -fsSL --proto '=https' --max-time 900 -o "$opt/new/otelcol.tar.gz" "$(get "$s" url)" || die "the collector's download failed"
    echo "$(get "$s" sha256)  $opt/new/otelcol.tar.gz" | sha256sum -c --quiet >/dev/null 2>&1 || { rm -rf "$opt/new"; die "the collector's download doesn't match its SHA-256; nothing was installed"; }
    tar -xzf "$opt/new/otelcol.tar.gz" -C "$opt/new" --no-same-owner otelcol-contrib
    rm "$opt/new/otelcol.tar.gz"
    chmod 0755 "$opt/new" "$opt/new/otelcol-contrib"
    mv "$opt/new" "$opt/$version"
  fi
  getent passwd "$name" >/dev/null || useradd --system --user-group --no-create-home --home-dir "$lib" --shell /usr/sbin/nologin "$name"
  mkdir -p "$etc/config/$config"
  cp "$d"/config/*.yaml "$etc/config/$config/"
  chmod 0755 "$etc/config/$config"
  chmod 0644 "$etc/config/$config"/*.yaml

  # The one before, kept until the new one is up.
  old=$d/old
  mkdir "$old"
  for f in "$unit" "$etc/service.env" "$etc/keys/host.token" "$etc/keys/host-ca.crt"; do [ -f "$f" ] && cp -p "$f" "$old/"; done
  was=$(readlink "$opt/current" 2>/dev/null || true)

  # In its own shell, and not in an if, so that set -e stops it at the first failure.
  set +e
  ( set -e; put_new ) 2> "$d/why"
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    why="$(tr '\n' ' ' < "$d/why" | cut -c1-300) $(last_error)"
    systemctl stop "$name" 2>/dev/null || true
    if [ -n "$was" ] && [ -f "$old/service.env" ]; then
      cp -p "$old/kit-otelcol.service" "$unit"
      cp -p "$old/service.env" "$etc/service.env"
      cp -p "$old/host.token" "$old/host-ca.crt" "$etc/keys/"
      ln -sfn "$was" "$opt/current"
      systemctl daemon-reload
      systemctl start "$name" || true
      wait_up "$(get "$old/service.env" KIT_OTEL_METRICS_PORT)" || die "the collector did not start with its new version or settings ($why), and the one before does not run either"
      die "the collector did not start with its new version or settings, so the one before runs again: $why"
    fi
    die "the collector did not start: $why"
  fi

  record() {
    for k in version config endpoint mark port; do echo "$k=$(get "$s" "$k")"; done
    echo "tested=$1"
  }
  record no > "$etc/installed"
  for x in "$opt"/*; do case "$x" in "$opt/$version" | "$opt/current") ;; *) rm -rf "$x" ;; esac; done
  for x in "$etc"/config/*; do [ "$x" = "$etc/config/$config" ] || rm -rf "$x"; done
  test_record "$d" "$endpoint"
  record yes > "$etc/installed"
  echo "the collector $version is running"
}

remove_it() {
  systemctl disable --now "$name" 2>/dev/null || true
  rm -f "$unit"
  systemctl daemon-reload
  rm -rf "$opt" "$etc" "$lib"
  rmdir /opt/kit /etc/kit 2>/dev/null || true
  if getent passwd "$name" >/dev/null; then userdel "$name"; fi
  echo "the collector, its account and its files are off this host (the host's own logs stay)"
}

[ "$(id -u)" = 0 ] || die "run this as root"
case "${1:-}" in
  status) status ;;
  install) [ -d "${2:-}" ] || die "install needs the folder with the files"; install_it "$2" ;;
  remove) remove_it ;;
  *) die "use: install-linux.sh status | install <folder> | remove" ;;
esac
