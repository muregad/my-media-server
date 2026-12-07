#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

readonly ALL_PROFILES="novpn,vpn,sabnzbd,prowlarr,sonarr,radarr,bazarr,jellyfin,seerr"
readonly ENV_FILE=".env"
readonly ENV_EXAMPLE=".env.example"

die() { echo "ERROR: $*" >&2; exit 1; }

require_env() {
  [[ -f "$ENV_FILE" ]] || die ".env not found. Run: ./stack.sh init"
}

getenv() {
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

has_profile() {
  local enabled="$1" name="$2"
  case ",$enabled," in
    *",$name,"*) return 0 ;;
    *) return 1 ;;
  esac
}

validate_profiles() {
  local enabled="$1"
  if has_profile "$enabled" novpn && has_profile "$enabled" vpn; then
    die "COMPOSE_PROFILES has both 'novpn' and 'vpn'. Use one, or run './stack.sh vpn on|off'."
  fi
}

print_urls() {
  local enabled="$1"
  echo "Local Web UIs (loopback only):"
  if has_profile "$enabled" novpn || has_profile "$enabled" vpn; then
    local qp; qp="$(getenv QBIT_PORT)"
    printf "  %-12s http://localhost:%s\n" "qBittorrent" "${qp:-8080}"
  fi
  for pair in \
    "sabnzbd:SABnzbd:SABNZBD_PORT:8085" \
    "prowlarr:Prowlarr:PROWLARR_PORT:9696" \
    "sonarr:Sonarr:SONARR_PORT:8989" \
    "radarr:Radarr:RADARR_PORT:7878" \
    "bazarr:Bazarr:BAZARR_PORT:6767" \
    "jellyfin:Jellyfin:JELLYFIN_PORT:8096" \
    "seerr:Seerr:SEERR_PORT:5055"
  do
    IFS=: read -r prof label var def <<< "$pair"
    if has_profile "$enabled" "$prof"; then
      local p; p="$(getenv "$var")"
      printf "  %-12s http://localhost:%s\n" "$label" "${p:-$def}"
    fi
  done
}

cmd_init() {
  local force="${1:-}"
  if [[ -f "$ENV_FILE" && "$force" != "--force" ]]; then
    die ".env already exists. Edit it directly or pass './stack.sh init --force' to regenerate."
  fi
  [[ -f "$ENV_EXAMPLE" ]] || die "$ENV_EXAMPLE missing."

  local puid pgid tz render_gid video_gid password
  puid="$(id -u)"
  pgid="$(id -g)"
  tz="UTC"
  if [[ -r /etc/timezone ]]; then
    tz="$(tr -d ' \t\r\n' < /etc/timezone)"
  elif [[ -L /etc/localtime ]]; then
    tz="$(readlink /etc/localtime | sed -E 's|.*/zoneinfo/||')"
  fi
  render_gid="$(getent group render 2>/dev/null | cut -d: -f3 || true)"; render_gid="${render_gid:-992}"
  video_gid="$(getent group video 2>/dev/null | cut -d: -f3 || true)"; video_gid="${video_gid:-44}"
  password="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

  umask 077
  sed -e "s|^PUID=.*|PUID=$puid|" \
      -e "s|^PGID=.*|PGID=$pgid|" \
      -e "s|^TZ=.*|TZ=$tz|" \
      -e "s|^ADMIN_PASS=.*|ADMIN_PASS=$password|" \
      -e "s|^RENDER_GID=.*|RENDER_GID=$render_gid|" \
      -e "s|^VIDEO_GID=.*|VIDEO_GID=$video_gid|" \
      "$ENV_EXAMPLE" > "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  echo "Initialized $ENV_FILE (mode 0600):"
  echo "  PUID=$puid PGID=$pgid TZ=$tz RENDER_GID=$render_gid VIDEO_GID=$video_gid"
  echo "  ADMIN_PASS=<generated 32-char random password saved in .env>"
  echo
  echo "Next: review .env (optional: VPN, Usenet, indexers), then run: ./stack.sh up"
}

cmd_up() {
  require_env
  local enabled; enabled="$(getenv COMPOSE_PROFILES)"
  validate_profiles "$enabled"
  echo "Enabled profiles: ${enabled:-<none>}"

  local disabled_svcs=()
  has_profile "$enabled" novpn    || disabled_svcs+=(qbittorrent)
  has_profile "$enabled" vpn      || disabled_svcs+=(qbittorrent-vpn gluetun)
  has_profile "$enabled" sabnzbd  || disabled_svcs+=(sabnzbd)
  has_profile "$enabled" prowlarr || disabled_svcs+=(prowlarr)
  has_profile "$enabled" sonarr   || disabled_svcs+=(sonarr)
  has_profile "$enabled" radarr   || disabled_svcs+=(radarr)
  has_profile "$enabled" bazarr   || disabled_svcs+=(bazarr)
  has_profile "$enabled" jellyfin || disabled_svcs+=(jellyfin)
  has_profile "$enabled" seerr    || disabled_svcs+=(seerr)
  if [[ ${#disabled_svcs[@]} -gt 0 ]]; then
    COMPOSE_PROFILES="$ALL_PROFILES" docker compose rm -sf "${disabled_svcs[@]}" >/dev/null 2>&1 || true
  fi

  ./configure.sh --prepare
  COMPOSE_PROFILES="$enabled" docker compose up -d --remove-orphans
  echo
  ./configure.sh
  echo
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose ps
  echo
  print_urls "$enabled"
}

cmd_down() {
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose down --remove-orphans
}

cmd_restart() {
  require_env
  local enabled; enabled="$(getenv COMPOSE_PROFILES)"
  validate_profiles "$enabled"
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose down --remove-orphans
  ./configure.sh --prepare
  COMPOSE_PROFILES="$enabled" docker compose up -d
  echo
  ./configure.sh
  echo
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose ps
}

cmd_configure() {
  require_env
  ./configure.sh
}

update_vpn_profile() {
  local target="$1" other current profiles p
  other="novpn"
  [[ "$target" == "novpn" ]] && other="vpn"
  current="$(getenv COMPOSE_PROFILES)"
  profiles=""
  local -a arr=()
  if [[ -n "$current" ]]; then
    IFS=',' read -ra arr <<< "$current"
  fi
  for p in "${arr[@]}"; do
    p="$(printf '%s' "$p" | tr -d '[:space:]')"
    [[ -z "$p" || "$p" == "$other" ]] && continue
    profiles="${profiles:+$profiles,}$p"
  done
  case ",$profiles," in
    *",$target,"*) ;;
    *) profiles="$target${profiles:+,$profiles}" ;;
  esac
  sed -i "s|^COMPOSE_PROFILES=.*|COMPOSE_PROFILES=$profiles|" "$ENV_FILE"
}

cmd_vpn() {
  require_env
  local sub="${1:-status}"
  case "$sub" in
    on)
      local wg_key wg_addr
      wg_key="$(getenv WIREGUARD_PRIVATE_KEY)"
      [[ -n "$wg_key" ]] || wg_key="$(getenv MULLVAD_PRIVATE_KEY)"
      wg_addr="$(getenv WIREGUARD_ADDRESSES)"
      if [[ -z "$wg_key" || -z "$wg_addr" ]]; then
        die "Set WIREGUARD_PRIVATE_KEY and WIREGUARD_ADDRESSES in .env first."
      fi
      echo "Switching COMPOSE_PROFILES to VPN mode..."
      update_vpn_profile vpn
      COMPOSE_PROFILES=novpn docker compose stop qbittorrent >/dev/null 2>&1 || true
      COMPOSE_PROFILES=novpn docker compose rm -f qbittorrent >/dev/null 2>&1 || true
      COMPOSE_PROFILES=vpn docker compose up -d gluetun qbittorrent-vpn
      echo "VPN ON. qBittorrent traffic now routes exclusively through Gluetun."
      docker compose --profile vpn ps
      ;;
    off)
      echo "Switching COMPOSE_PROFILES to direct (novpn) mode..."
      update_vpn_profile novpn
      COMPOSE_PROFILES=vpn docker compose stop qbittorrent-vpn gluetun >/dev/null 2>&1 || true
      COMPOSE_PROFILES=vpn docker compose rm -f qbittorrent-vpn gluetun >/dev/null 2>&1 || true
      COMPOSE_PROFILES=novpn docker compose up -d qbittorrent
      echo "VPN OFF. qBittorrent is on the direct connection."
      docker compose --profile novpn ps
      ;;
    status)
      local enabled; enabled="$(getenv COMPOSE_PROFILES)"
      if has_profile "$enabled" vpn; then
        echo "Configured mode: VPN (gluetun + qbittorrent-vpn)"
      elif has_profile "$enabled" novpn; then
        echo "Configured mode: DIRECT (novpn)"
      else
        echo "Configured mode: torrent client disabled"
      fi
      docker compose --profile novpn --profile vpn ps
      ;;
    *)
      die "usage: $0 vpn {on|off|status}"
      ;;
  esac
}

cmd_status() {
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose ps
  if [[ -f "$ENV_FILE" ]]; then
    echo
    print_urls "$(getenv COMPOSE_PROFILES)"
  fi
}

cmd_logs() {
  COMPOSE_PROFILES="$ALL_PROFILES" docker compose logs -f --tail=100 "$@"
}

cmd_update() {
  require_env
  local enabled; enabled="$(getenv COMPOSE_PROFILES)"
  validate_profiles "$enabled"
  COMPOSE_PROFILES="$enabled" docker compose pull
  ./configure.sh --prepare
  COMPOSE_PROFILES="$enabled" docker compose up -d --remove-orphans
  ./configure.sh
}

cmd_doctor() {
  local issues=0
  echo "Running HTPC health checks..."

  if [[ ! -f "$ENV_FILE" ]]; then
    echo "  [FAIL] .env missing (run: ./stack.sh init)"
    issues=$((issues + 1))
  else
    local enabled; enabled="$(getenv COMPOSE_PROFILES)"
    if has_profile "$enabled" novpn && has_profile "$enabled" vpn; then
      echo "  [FAIL] COMPOSE_PROFILES contains both novpn and vpn"
      issues=$((issues + 1))
    else
      echo "  [ OK ] COMPOSE_PROFILES: $enabled"
    fi
  fi

  if [[ -d /dev/dri ]]; then
    echo "  [ OK ] /dev/dri present for Jellyfin hardware transcoding"
  else
    echo "  [INFO] /dev/dri not found (remove devices/group_add in docker-compose.yml if no GPU)"
  fi

  if COMPOSE_PROFILES="$ALL_PROFILES" docker compose config -q 2>/dev/null; then
    echo "  [ OK ] docker-compose.yml syntax valid"
  else
    echo "  [FAIL] docker-compose.yml validation failed"
    issues=$((issues + 1))
  fi

  local exposed
  exposed="$(COMPOSE_PROFILES="$ALL_PROFILES" docker compose ps --format '{{.Name}} {{.Publishers}}' 2>/dev/null \
    | grep -E '0\.0\.0\.0:|:::' || true)"
  if [[ -z "$exposed" ]]; then
    echo "  [ OK ] All published ports bound to loopback only"
  else
    echo "  [FAIL] Non-loopback port exposure detected:"
    echo "$exposed"
    issues=$((issues + 1))
  fi

  if [[ $issues -eq 0 ]]; then
    echo "Health checks passed."
  else
    echo "Health checks completed with $issues issue(s)."
    return 1
  fi
}

usage() {
  cat <<'EOF'
Usage: ./stack.sh <command> [args]

Commands:
  init [--force]     Create .env (mode 0600), auto-detect UID/GID/GPU/TZ, generate ADMIN_PASS
  up | apply         Start enabled profiles, stop disabled ones, and wire services
  down               Stop and remove all containers
  restart            Recreate enabled services and re-run wiring
  configure          Re-run idempotent service wiring (configure.sh)
  vpn {on|off|status} Toggle WireGuard VPN mode in .env and apply immediately
  status             Show container status and local Web UI URLs
  logs [service]     Follow logs for all or a single service
  update             Pull updated images and recreate enabled services
  doctor             Run health checks
EOF
}

cmd="${1:-}"
shift || true
case "$cmd" in
  init)        cmd_init "$@" ;;
  up|apply)    cmd_up ;;
  down)        cmd_down ;;
  restart)     cmd_restart ;;
  configure)   cmd_configure ;;
  vpn)         cmd_vpn "$@" ;;
  status)      cmd_status ;;
  logs)        cmd_logs "$@" ;;
  update)      cmd_update ;;
  doctor)      cmd_doctor ;;
  ""|-h|--help|help) usage ;;
  *)           usage >&2; exit 1 ;;
esac
