#!/usr/bin/env bash
# GeoShift CLI. Usage: geoshift <command>
set -euo pipefail

GEOSHIFT_LIB="${GEOSHIFT_LIB:-/usr/local/lib/geoshift}"
MIHOMO_API="http://127.0.0.1:9090"

SERVICES=(geoshift-tunnel-us.service geoshift-tunnel-jp.service geoshift-mihomo.service)

usage() {
  echo "Usage: geoshift <command>"
  echo ""
  echo "Commands (no elevated privileges required unless noted):"
  echo "  config   Run the configuration wizard (geoshift.env, NordVPN, custom rules)"
  echo "  sync     Fetch latest config and rules from GitHub, write to config dir"
  echo "  reload   Reload Mihomo config via REST API (no restart needed)"
  echo "  test     Test one tunnel: geoshift test <us|jp>"
  echo "  status   Show running/stopped state of all GeoShift systemd services"
  echo "  start    Start all GeoShift services in correct order  [requires sudo]"
  echo "  stop     Stop all GeoShift services                    [requires sudo]"
  echo "  restart  Stop then re-start all services in correct order  [requires sudo]"
  exit 1
}

geoshift_test() {
  local region port label proxy
  region="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$region" in
    us) port=1080 ;;
    jp) port=1081 ;;
    *)
      echo "Usage: geoshift test <us|jp>" >&2
      exit 1
      ;;
  esac
  label="$(printf '%s' "$region" | tr '[:lower:]' '[:upper:]')"
  proxy="socks5h://127.0.0.1:${port}"
  echo "geoshift test ${label}"
  echo "  tunnel     ${label} SOCKS5 127.0.0.1:${port}"

  if timeout 1 bash -c "echo >/dev/tcp/127.0.0.1/${port}" 2>/dev/null; then
    echo "  listen     up"
  else
    echo "  listen     down"
    echo "  verdict    tunnel is not listening"
    exit 1
  fi

  if ! command -v curl >/dev/null 2>&1; then
    echo "  verdict    curl not found"
    exit 1
  fi

  local raw code time_s size speed body
  probe() {
    local url="$1" timeout_s="$2" keep_body="$3"
    if [[ "$keep_body" == "yes" ]]; then
      raw="$(curl -sS --max-time "$timeout_s" --proxy "$proxy" -w 'code=%{http_code} time=%{time_total} size=%{size_download} speed=%{speed_download}' "$url" 2>&1 || true)"
    else
      raw="$(curl -sS -o /dev/null --max-time "$timeout_s" --proxy "$proxy" -w 'code=%{http_code} time=%{time_total} size=%{size_download} speed=%{speed_download}' "$url" 2>&1 || true)"
    fi
    if [[ "$raw" =~ code=([0-9]+) ]]; then code="${BASH_REMATCH[1]}"; else code="000"; fi
    if [[ "$raw" =~ time=([0-9.]+) ]]; then time_s="${BASH_REMATCH[1]}"; else time_s="?"; fi
    if [[ "$raw" =~ size=([0-9]+) ]]; then size="${BASH_REMATCH[1]}"; else size="0"; fi
    if [[ "$raw" =~ speed=([0-9.]+) ]]; then speed="${BASH_REMATCH[1]}"; else speed="0"; fi
    if [[ "$keep_body" == "yes" ]]; then
      body="$(printf '%s' "$raw" | tr -d '[:space:]')"
      body="${body%%code=*}"
    else
      body=""
    fi
  }

  probe "https://api.ipify.org" 8 yes
  if printf '%s' "$body" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' && [[ "$code" == "200" ]]; then
    echo "  exit ip    ${body}  (${time_s}s)"
  else
    echo "  exit ip    failed  (code=${code} time=${time_s}s)"
    echo "  verdict    tunnel is listening but did not return an exit IP"
    exit 1
  fi

  probe "https://www.gstatic.com/generate_204" 8 no
  echo "  latency    generate_204 ${code} in ${time_s}s"
  local lat_code="$code"

  probe "https://speed.cloudflare.com/__down?bytes=262144" 12 no
  local down_code="$code" down_size="$size" down_time="$time_s"
  local kbps
  kbps="$(awk -v s="$speed" 'BEGIN { printf "%.0f", s / 1024 }')"
  local kb
  kb="$(awk -v s="$down_size" 'BEGIN { printf "%.0f", s / 1024 }')"
  echo "  download   ${kb} KB in ${down_time}s (${kbps} KB/s)"

  local site host
  for site in "https://claude.ai/" "https://chatgpt.com/"; do
    probe "$site" 12 no
    host="${site#https://}"
    host="${host%/}"
    printf "  %-10s %s in %ss\n" "$host" "$code" "$time_s"
  done

  echo "  note       403 from curl on claude.ai is the Cloudflare check, not a dead tunnel"
  if [[ "$lat_code" == "204" && "$down_code" == "200" && "$down_size" -ge 262144 ]]; then
    echo "  verdict    tunnel is passing traffic"
  else
    echo "  verdict    tunnel is up, but slow or incomplete"
  fi
}

cmd="${1:-}"
[[ -n "$cmd" ]] || usage

case "$cmd" in
  config)
    exec "$GEOSHIFT_LIB/geoshift-config.sh"
    ;;
  sync)
    exec "$GEOSHIFT_LIB/geoshift-sync.sh"
    ;;
  test)
    geoshift_test "${2:-}"
    ;;
  reload)
    echo "geoshift: reloading Mihomo config..."
    if curl -sf -X PUT "$MIHOMO_API/configs?force=true" \
        -H "Content-Type: application/json" -d '{}' >/dev/null 2>&1; then
      echo "geoshift: reloaded via API"
    else
      echo "geoshift: API not reachable, restarting systemd service..."
      sudo systemctl restart geoshift-mihomo.service
    fi
    ;;
  status)
    for svc in "${SERVICES[@]}"; do
      state=$(systemctl is-active "$svc" 2>/dev/null || true)
      printf "  %-40s %s\n" "$svc" "$state"
    done
    ;;
  stop)
    # Stop Mihomo first (it depends on tunnels), then tunnels
    echo "geoshift: stopping all services..."
    sudo systemctl stop geoshift-mihomo.service geoshift-tunnel-us.service geoshift-tunnel-jp.service
    echo "geoshift: all services stopped."
    ;;
  start)
    # Start tunnels first, then Mihomo after a short wait
    echo "geoshift: starting tunnel services..."
    sudo systemctl start geoshift-tunnel-us.service geoshift-tunnel-jp.service
    echo "  Waiting 5 s for tunnels to come up..."
    sleep 5
    echo "  Starting geoshift-mihomo.service..."
    sudo systemctl start geoshift-mihomo.service
    echo "geoshift: all services started."
    ;;
  restart)
    echo "geoshift: stopping all services..."
    sudo systemctl stop geoshift-mihomo.service geoshift-tunnel-us.service geoshift-tunnel-jp.service
    echo "  Starting tunnel services..."
    sudo systemctl start geoshift-tunnel-us.service geoshift-tunnel-jp.service
    echo "  Waiting 5 s for tunnels to come up..."
    sleep 5
    echo "  Starting geoshift-mihomo.service..."
    sudo systemctl start geoshift-mihomo.service
    echo "geoshift: all services restarted."
    ;;
  *)
    echo "geoshift: unknown command: $cmd" >&2
    usage
    ;;
esac
