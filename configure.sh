#!/usr/bin/env bash
set -uo pipefail

cd "$(dirname "$0")" || exit 1

ENV_FILE=".env"
[[ -f "$ENV_FILE" ]] || { echo "ERROR: .env not found. Run: ./stack.sh init" >&2; exit 1; }

getenv() {
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

ADMIN_USER="$(getenv ADMIN_USER)"
[[ -n "$ADMIN_USER" ]] || ADMIN_USER="$(getenv QBIT_USER)"
[[ -n "$ADMIN_USER" ]] || ADMIN_USER="admin"

ADMIN_PASS="$(getenv ADMIN_PASS)"
[[ -n "$ADMIN_PASS" ]] || ADMIN_PASS="$(getenv QBIT_PASS)"
[[ -n "$ADMIN_PASS" ]] || { echo "ERROR: ADMIN_PASS is empty in .env" >&2; exit 1; }

PROFILES="$(getenv COMPOSE_PROFILES)"
has_profile() { case ",$PROFILES," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

CONFIG_DIR="$(getenv CONFIG_DIR)"; CONFIG_DIR="${CONFIG_DIR:-./config}"
DATA_DIR="$(getenv DATA_DIR)"; DATA_DIR="${DATA_DIR:-./data}"
JELLYFIN_SERVER_NAME="$(getenv JELLYFIN_SERVER_NAME)"; JELLYFIN_SERVER_NAME="${JELLYFIN_SERVER_NAME:-HTPC}"
QBIT_PORT="$(getenv QBIT_PORT)"; QBIT_PORT="${QBIT_PORT:-8080}"
SABNZBD_PORT="$(getenv SABNZBD_PORT)"; SABNZBD_PORT="${SABNZBD_PORT:-8085}"
PROWLARR_PORT="$(getenv PROWLARR_PORT)"; PROWLARR_PORT="${PROWLARR_PORT:-9696}"
SONARR_PORT="$(getenv SONARR_PORT)"; SONARR_PORT="${SONARR_PORT:-8989}"
RADARR_PORT="$(getenv RADARR_PORT)"; RADARR_PORT="${RADARR_PORT:-7878}"
BAZARR_PORT="$(getenv BAZARR_PORT)"; BAZARR_PORT="${BAZARR_PORT:-6767}"
JELLYFIN_PORT="$(getenv JELLYFIN_PORT)"; JELLYFIN_PORT="${JELLYFIN_PORT:-8096}"
SEERR_PORT="$(getenv SEERR_PORT)"; SEERR_PORT="${SEERR_PORT:-5055}"

SAB_KEY=""
SONARR_KEY=""
RADARR_KEY=""

log() { printf '  [configure] %s\n' "$*"; }
warn() { printf '  [configure] WARN: %s\n' "$*" >&2; }

wait_http() {
  local url="$1" name="$2" attempts="${3:-60}" i
  for ((i = 0; i < attempts; i++)); do
    if curl --noproxy '*' -fsS -o /dev/null --max-time 3 "$url" 2>/dev/null; then
      return 0
    fi
    sleep 2
  done
  warn "$name not reachable at $url"
  return 1
}

wait_file() {
  local path="$1" name="$2" attempts="${3:-60}" i
  for ((i = 0; i < attempts; i++)); do
    [[ -s "$path" ]] && return 0
    sleep 2
  done
  warn "$name file not found at $path"
  return 1
}

wait_xml_api_key() {
  local path="$1" name="$2" key
  wait_file "$path" "$name" 45 || return 1
  key="$(sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$path" | head -n 1)"
  [[ -n "$key" ]] || { warn "no API key found for $name"; return 1; }
  printf '%s' "$key"
}

wait_ini_api_key() {
  local path="$1" name="$2" key
  wait_file "$path" "$name" 45 || return 1
  key="$(sed -n 's/^[[:space:]]*api_key[[:space:]]*=[[:space:]]*//p' "$path" | head -n 1)"
  [[ -n "$key" ]] || { warn "no API key found for $name"; return 1; }
  printf '%s' "$key"
}

ensure_dirs() {
  mkdir -p "$CONFIG_DIR" \
    "$DATA_DIR/torrents/tv" "$DATA_DIR/torrents/movies" "$DATA_DIR/torrents/incomplete" \
    "$DATA_DIR/usenet/tv" "$DATA_DIR/usenet/movies" "$DATA_DIR/usenet/incomplete" \
    "$DATA_DIR/media/tv" "$DATA_DIR/media/movies" \
    "$CONFIG_DIR/seerr"
}

# --- qBittorrent -----------------------------------------------------------

qbit_login() {
  local jar="$1" base="$2" user="$3" pass="$4" body
  body="$(curl --noproxy '*' -sS -c "$jar" -b "$jar" -X POST \
    --data-urlencode "username=$user" --data-urlencode "password=$pass" \
    "$base/api/v2/auth/login" || true)"
  [[ "$body" != "Fails." ]]
}

setup_qbittorrent() {
  if ! has_profile novpn && ! has_profile vpn; then
    log "torrent client disabled, skipping qBittorrent"
    return
  fi

  local base="http://127.0.0.1:$QBIT_PORT"
  wait_http "$base" qBittorrent || return

  local jar container logged_in tmp prefs cat
  jar="$(mktemp)"
  container="qbittorrent"
  has_profile vpn && container="qbittorrent-vpn"
  logged_in=0

  if qbit_login "$jar" "$base" "$ADMIN_USER" "$ADMIN_PASS"; then
    logged_in=1
  fi
  if [[ $logged_in -eq 0 ]]; then
    tmp="$(docker logs "$container" 2>&1 | sed -n 's/.*temporary password[^:]*:[[:space:]]*//p' | tail -n 1 || true)"
    if [[ -n "$tmp" ]] && qbit_login "$jar" "$base" "$ADMIN_USER" "$tmp"; then
      logged_in=1
    fi
  fi
  if [[ $logged_in -eq 0 ]]; then
    warn "qBittorrent: could not authenticate; check ADMIN_USER/ADMIN_PASS"
    rm -f "$jar"
    return
  fi

  prefs="$(jq -cn --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{
    web_ui_username: $u,
    web_ui_password: $p,
    save_path: "/data/torrents",
    temp_path_enabled: true,
    temp_path: "/data/torrents/incomplete",
    bypass_local_auth: false,
    bypass_auth_subnet_whitelist_enabled: false,
    web_ui_csrf_protection_enabled: true,
    web_ui_clickjacking_protection_enabled: true,
    web_ui_host_header_validation_enabled: true
  }')"
  curl --noproxy '*' -sS -b "$jar" -c "$jar" -X POST \
    --data-urlencode "json=$prefs" "$base/api/v2/app/setPreferences" >/dev/null || true

  if ! qbit_login "$jar" "$base" "$ADMIN_USER" "$ADMIN_PASS"; then
    warn "qBittorrent: failed to re-authenticate after updating preferences"
    rm -f "$jar"
    return
  fi

  for cat in tv movies; do
    curl --noproxy '*' -sS -b "$jar" -c "$jar" -X POST \
      --data-urlencode "category=$cat" --data-urlencode "savePath=/data/torrents/$cat" \
      "$base/api/v2/torrents/createCategory" >/dev/null || true
    curl --noproxy '*' -sS -b "$jar" -c "$jar" -X POST \
      --data-urlencode "category=$cat" --data-urlencode "savePath=/data/torrents/$cat" \
      "$base/api/v2/torrents/editCategory" >/dev/null || true
  done

  log "qBittorrent ready (user=$ADMIN_USER, categories tv/movies)"
  rm -f "$jar"
}

# --- SABnzbd ---------------------------------------------------------------

sab_post() {
  local api_key="$1"; shift
  curl --noproxy '*' -sS -X POST "$@" \
    --data-urlencode "apikey=$api_key" --data-urlencode "output=json" \
    "http://127.0.0.1:$SABNZBD_PORT/api" >/dev/null || true
}

setup_sabnzbd() {
  if ! has_profile sabnzbd; then
    log "sabnzbd disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$SABNZBD_PORT"
  wait_http "$base" sabnzbd || return

  SAB_KEY="$(wait_ini_api_key "$CONFIG_DIR/sabnzbd/sabnzbd.ini" sabnzbd)" || return

  local kv cat
  for kv in \
    "complete_dir=/data/usenet" \
    "download_dir=/data/usenet/incomplete" \
    "host_whitelist=sabnzbd,localhost,127.0.0.1,::1" \
    "username=$ADMIN_USER" \
    "password=$ADMIN_PASS"
  do
    sab_post "$SAB_KEY" -d "mode=set_config" -d "section=misc" \
      -d "keyword=${kv%%=*}" --data-urlencode "value=${kv#*=}"
  done

  for cat in tv movies; do
    sab_post "$SAB_KEY" -d "mode=set_config" -d "section=categories" -d "keyword=$cat" \
      --data-urlencode "name=$cat" --data-urlencode "dir=$cat" \
      -d "priority=0" -d "script=Default" --data-urlencode "newzbin=" --data-urlencode "pp="
  done

  log "sabnzbd ready (auth user=$ADMIN_USER, dirs, categories, host whitelist)"

  local usenet_host usenet_user usenet_pass
  usenet_host="$(getenv USENET_HOST)"
  usenet_user="$(getenv USENET_USER)"
  usenet_pass="$(getenv USENET_PASS)"
  if [[ -n "$usenet_host" && -n "$usenet_user" && -n "$usenet_pass" ]]; then
    local usenet_port usenet_ssl usenet_conn ssl_flag
    usenet_port="$(getenv USENET_PORT)"; usenet_port="${usenet_port:-563}"
    usenet_ssl="$(getenv USENET_SSL)"; usenet_ssl="${usenet_ssl:-1}"
    usenet_conn="$(getenv USENET_CONNECTIONS)"; usenet_conn="${usenet_conn:-8}"
    ssl_flag=0
    [[ "$usenet_ssl" == "1" ]] && ssl_flag=1
    sab_post "$SAB_KEY" -d "mode=set_config" -d "section=servers" -d "keyword=usenet" \
      --data-urlencode "displayname=$usenet_host" --data-urlencode "host=$usenet_host" \
      --data-urlencode "port=$usenet_port" --data-urlencode "username=$usenet_user" \
      --data-urlencode "password=$usenet_pass" --data-urlencode "connections=$usenet_conn" \
      --data-urlencode "ssl=$ssl_flag" --data-urlencode "ssl_verify=2" \
      --data-urlencode "enable=1" --data-urlencode "priority=0"
    log "sabnzbd: Usenet provider configured ($usenet_host)"
  else
    log "sabnzbd: Usenet provider not set (fill USENET_* in .env to enable)"
  fi
}

# --- Servarr (*arr) --------------------------------------------------------

arr_get() {
  local base="$1" ver="$2" key="$3" path="$4"
  curl --noproxy '*' -fsS -H "X-Api-Key: $key" "$base/api/$ver$path"
}

setup_arr_auth() {
  local base="$1" ver="$2" key="$3" cfg code
  cfg="$(arr_get "$base" "$ver" "$key" "/config/host" || true)"
  [[ -n "$cfg" ]] || { warn "could not read host config"; return; }
  cfg="$(jq -c --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
    '.authenticationMethod="forms" | .authenticationRequired="enabled" | .username=$u | .password=$p | .passwordConfirmation=$p' \
    <<< "$cfg")"
  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X PUT \
    -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$cfg" \
    "$base/api/$ver/config/host")"
  log "auth=forms user=$ADMIN_USER (HTTP $code)"
}

setup_arr_root_folder() {
  local base="$1" ver="$2" key="$3" folder="$4" existing code
  existing="$(arr_get "$base" "$ver" "$key" "/rootfolder" || echo '[]')"
  if jq -e --arg p "$folder" '.[] | select(.path==$p)' >/dev/null <<< "$existing"; then
    log "root folder $folder OK"
    return
  fi
  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
    -H "X-Api-Key: $key" -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg p "$folder" '{path:$p}')" \
    "$base/api/$ver/rootfolder")"
  log "added root folder $folder (HTTP $code)"
}

setup_arr_download_client() {
  local base="$1" ver="$2" key="$3" impl="$4" display="$5" overrides="$6"
  local existing id schema payload test_code code

  existing="$(arr_get "$base" "$ver" "$key" "/downloadclient" || echo '[]')"
  id="$(jq -r --arg impl "$impl" 'first(.[] | select(.implementation==$impl) | .id) // empty' <<< "$existing")"

  if [[ -n "$id" ]]; then
    payload="$(arr_get "$base" "$ver" "$key" "/downloadclient/$id")"
  else
    schema="$(arr_get "$base" "$ver" "$key" "/downloadclient/schema" || echo '[]')"
    payload="$(jq -c --arg impl "$impl" 'first(.[] | select(.implementation==$impl))' <<< "$schema")"
    [[ -n "$payload" ]] || { warn "schema for $impl not found"; return; }
    payload="$(jq -c --arg name "$display" '.name=$name' <<< "$payload")"
  fi

  payload="$(jq -c --argjson o "$overrides" \
    '.enable=true | .fields = [ .fields[] | if ($o[.name] != null) then .value=$o[.name] else . end ]' \
    <<< "$payload")"

  test_code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
    -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
    "$base/api/$ver/downloadclient/test")"
  if [[ "$test_code" != "200" && "$test_code" != "204" ]]; then
    warn "$display connection test returned HTTP $test_code"
    return
  fi

  if [[ -n "$id" ]]; then
    code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X PUT \
      -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
      "$base/api/$ver/downloadclient/$id")"
  else
    code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
      -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
      "$base/api/$ver/downloadclient")"
  fi
  log "$display client configured (HTTP $code)"
}

setup_arr() {
  local app="$1" port="$2" cat_field="$3" category="$4" root_folder="$5"
  if ! has_profile "$app"; then
    log "$app disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$port" key overrides
  wait_http "$base" "$app" || return
  key="$(wait_xml_api_key "$CONFIG_DIR/$app/config.xml" "$app")" || return
  if [[ "$app" == "sonarr" ]]; then SONARR_KEY="$key"; else RADARR_KEY="$key"; fi

  if has_profile novpn || has_profile vpn; then
    overrides="$(jq -cn --arg host qbittorrent --argjson port "$QBIT_PORT" \
      --arg user "$ADMIN_USER" --arg pass "$ADMIN_PASS" --arg field "$cat_field" --arg cat "$category" \
      '{host:$host,port:$port,useSsl:false,username:$user,password:$pass} + {($field):$cat}')"
    setup_arr_download_client "$base" v3 "$key" "QBittorrent" "qBittorrent" "$overrides"
  fi

  if [[ -n "$SAB_KEY" ]]; then
    overrides="$(jq -cn --arg host sabnzbd --argjson port 8080 --arg key "$SAB_KEY" \
      --arg field "$cat_field" --arg cat "$category" \
      '{host:$host,port:$port,useSsl:false,apiKey:$key,username:"",password:""} + {($field):$cat}')"
    setup_arr_download_client "$base" v3 "$key" "Sabnzbd" "SABnzbd" "$overrides"
  fi

  setup_arr_root_folder "$base" v3 "$key" "$root_folder"
  setup_arr_auth "$base" v3 "$key"
}

# --- Prowlarr --------------------------------------------------------------

setup_prowlarr_indexers() {
  local base="$1" key="$2" csv schema existing name payload id test_code code
  csv="$(getenv PROWLARR_INDEXERS)"
  [[ -n "$csv" ]] || { log "prowlarr: no PROWLARR_INDEXERS configured"; return; }

  schema="$(arr_get "$base" v1 "$key" "/indexer/schema" || echo '[]')"
  existing="$(arr_get "$base" v1 "$key" "/indexer" || echo '[]')"

  local -a names
  IFS=',' read -ra names <<< "$csv"
  for name in "${names[@]}"; do
    name="$(sed 's/^[[:space:]]*//;s/[[:space:]]*$//' <<< "$name")"
    [[ -n "$name" ]] || continue

    payload="$(jq -c --arg n "$name" 'first(.[] | select(.name==$n))' <<< "$schema")"
    if [[ -z "$payload" ]]; then
      warn "prowlarr: indexer \"$name\" not found in schema"
      continue
    fi
    payload="$(jq -c '.appProfileId=1 | .enable=true' <<< "$payload")"

    id="$(jq -r --arg n "$name" 'first(.[] | select(.name==$n) | .id) // empty' <<< "$existing")"
    if [[ -n "$id" ]]; then
      payload="$(jq -c --argjson id "$id" '.id=$id' <<< "$payload")"
    fi

    test_code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
      -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
      "$base/api/v1/indexer/test")"
    if [[ "$test_code" != "200" ]]; then
      warn "prowlarr: indexer \"$name\" test failed (HTTP $test_code)"
      continue
    fi

    if [[ -n "$id" ]]; then
      code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X PUT \
        -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
        "$base/api/v1/indexer/$id")"
    else
      code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
        -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
        "$base/api/v1/indexer")"
    fi
    log "prowlarr: indexer \"$name\" configured (HTTP $code)"
  done
}

add_prowlarr_app() {
  local base="$1" key="$2" existing="$3" impl="$4" contract="$5" base_url="$6" cats="$7" api_key="$8"
  local id payload test_code code

  id="$(jq -r --arg impl "$impl" 'first(.[] | select(.name==$impl and .implementation==$impl) | .id) // empty' <<< "$existing")"
  payload="$(jq -cn --arg impl "$impl" --arg contract "$contract" --arg baseUrl "$base_url" \
    --arg key "$api_key" --argjson cats "$cats" '{
      name: $impl,
      syncLevel: "fullSync",
      implementation: $impl,
      implementationName: $impl,
      configContract: $contract,
      fields: [
        {name:"prowlarrUrl", value:"http://prowlarr:9696"},
        {name:"baseUrl", value:$baseUrl},
        {name:"apiKey", value:$key},
        {name:"syncCategories", value:$cats}
      ],
      tags: []
    }')"
  if [[ -n "$id" ]]; then
    payload="$(jq -c --argjson id "$id" '.id=$id' <<< "$payload")"
  fi

  test_code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
    -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
    "$base/api/v1/applications/test")"
  if [[ "$test_code" != "200" ]]; then
    warn "prowlarr->$impl test failed (HTTP $test_code)"
    return
  fi

  if [[ -n "$id" ]]; then
    code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X PUT \
      -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
      "$base/api/v1/applications/$id")"
  else
    code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST \
      -H "X-Api-Key: $key" -H 'Content-Type: application/json' -d "$payload" \
      "$base/api/v1/applications")"
  fi
  log "prowlarr->$impl configured (HTTP $code)"
}

setup_prowlarr() {
  if ! has_profile prowlarr; then
    log "prowlarr disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$PROWLARR_PORT" key existing
  wait_http "$base" prowlarr || return
  key="$(wait_xml_api_key "$CONFIG_DIR/prowlarr/config.xml" prowlarr)" || return

  setup_arr_auth "$base" v1 "$key"
  setup_prowlarr_indexers "$base" "$key"

  existing="$(arr_get "$base" v1 "$key" "/applications" || echo '[]')"
  if [[ -n "$SONARR_KEY" ]]; then
    add_prowlarr_app "$base" "$key" "$existing" "Sonarr" "SonarrSettings" \
      "http://sonarr:8989" "[5000,5010,5020,5030,5040,5045,5050,5090]" "$SONARR_KEY"
  fi
  if [[ -n "$RADARR_KEY" ]]; then
    add_prowlarr_app "$base" "$key" "$existing" "Radarr" "RadarrSettings" \
      "http://radarr:7878" "[2000,2010,2020,2030,2040,2045,2050,2060,2070,2080,2090]" "$RADARR_KEY"
  fi

  curl --noproxy '*' -sS -o /dev/null -X POST -H "X-Api-Key: $key" \
    -H 'Content-Type: application/json' -d '{"name":"ApplicationIndexerSync"}' \
    "$base/api/v1/command" || true
  log "prowlarr: triggered indexer sync"
}

# --- Bazarr ----------------------------------------------------------------

yaml_set() {
  local file="$1" section="$2" key="$3" value="$4"
  awk -v sec="$section" -v key="$key" -v val="$value" '
    BEGIN { in_sec = 0 }
    /^[A-Za-z0-9_]+:[[:space:]]*$/ { in_sec = ($0 == sec ":") }
    in_sec && match($0, /^[[:space:]]+/) {
      indent = substr($0, RSTART, RLENGTH)
      if ($0 ~ "^[[:space:]]+" key ":") { print indent key ": " val; next }
    }
    { print }
  ' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

setup_bazarr() {
  if ! has_profile bazarr; then
    log "bazarr disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$BAZARR_PORT"
  wait_http "$base" bazarr || return

  local cfg="$CONFIG_DIR/bazarr/config/config.yaml"
  wait_file "$cfg" bazarr 45 || return

  local md5
  md5="$(printf '%s' "$ADMIN_PASS" | md5sum | cut -d' ' -f1)"

  yaml_set "$cfg" auth type form
  yaml_set "$cfg" auth username "$ADMIN_USER"
  yaml_set "$cfg" auth password "$md5"
  if [[ -n "$SONARR_KEY" ]]; then
    yaml_set "$cfg" general use_sonarr true
  else
    yaml_set "$cfg" general use_sonarr false
  fi
  if [[ -n "$RADARR_KEY" ]]; then
    yaml_set "$cfg" general use_radarr true
  else
    yaml_set "$cfg" general use_radarr false
  fi

  if [[ -n "$SONARR_KEY" ]]; then
    yaml_set "$cfg" sonarr ip sonarr
    yaml_set "$cfg" sonarr port "$SONARR_PORT"
    yaml_set "$cfg" sonarr apikey "$SONARR_KEY"
    yaml_set "$cfg" sonarr base_url "''"
    yaml_set "$cfg" sonarr ssl false
  fi
  if [[ -n "$RADARR_KEY" ]]; then
    yaml_set "$cfg" radarr ip radarr
    yaml_set "$cfg" radarr port "$RADARR_PORT"
    yaml_set "$cfg" radarr apikey "$RADARR_KEY"
    yaml_set "$cfg" radarr base_url "''"
    yaml_set "$cfg" radarr ssl false
  fi

  COMPOSE_PROFILES="$PROFILES" docker compose stop bazarr >/dev/null 2>&1 || true
  COMPOSE_PROFILES="$PROFILES" docker compose start bazarr >/dev/null 2>&1 || true
  wait_http "$base" bazarr || true
  log "bazarr: auth + *arr wiring applied (user=$ADMIN_USER)"
}

# --- Jellyfin --------------------------------------------------------------

setup_jellyfin() {
  if ! has_profile jellyfin; then
    log "jellyfin disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$JELLYFIN_PORT"
  wait_http "$base/System/Info/Public" jellyfin 90 || return

  local wizard_done
  wizard_done="$(curl --noproxy '*' -fsS "$base/System/Info/Public" | jq -r '.StartupWizardCompleted // false' || echo false)"

  if [[ "$wizard_done" != "true" ]]; then
    log "jellyfin: completing startup wizard (user=$ADMIN_USER)"
    curl --noproxy '*' -sS -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{Name:$u,Password:$p}')" \
      "$base/Startup/User" || true
    curl --noproxy '*' -sS -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg n "$JELLYFIN_SERVER_NAME" \
        '{ServerName:$n,UICulture:"en-US",MetadataCountryCode:"US",PreferredMetadataLanguage:"en"}')" \
      "$base/Startup/Configuration" || true
    curl --noproxy '*' -sS -o /dev/null -X POST -H 'Content-Type: application/json' \
      -d '{"EnableRemoteAccess":false,"EnableAutomaticPortMapping":false}' \
      "$base/Startup/RemoteAccess" || true
    curl --noproxy '*' -sS -o /dev/null -X POST "$base/Startup/Complete" || true
  fi

  local token="" i
  for ((i = 0; i < 10; i++)); do
    token="$(curl --noproxy '*' -sS -X POST \
      -H 'Authorization: MediaBrowser Client="htpc-configure", Device="htpc", DeviceId="htpc-configure", Version="2.0.0"' \
      -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" '{Username:$u,Pw:$p}')" \
      "$base/Users/AuthenticateByName" | jq -r '.AccessToken // empty' || true)"
    [[ -n "$token" ]] && break
    sleep 2
  done

  if [[ -z "$token" ]]; then
    warn "jellyfin: could not authenticate as $ADMIN_USER; libraries not verified"
    return
  fi

  local auth="Authorization: MediaBrowser Token=\"$token\""
  local libs name ctype path code
  libs="$(curl --noproxy '*' -fsS -H "$auth" "$base/Library/VirtualFolders" || echo '[]')"

  for spec in "TV:tvshows:/data/media/tv" "Movies:movies:/data/media/movies"; do
    IFS=: read -r name ctype path <<< "$spec"
    if jq -e --arg n "$name" '.[] | select(.Name==$n)' >/dev/null <<< "$libs"; then
      log "jellyfin: $name library OK"
      continue
    fi
    code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST -H "$auth" \
      "$base/Library/VirtualFolders?name=$name&collectionType=$ctype&paths=$path&refreshLibrary=true")"
    log "jellyfin: added $name library (HTTP $code)"
  done
}

# --- Seerr -----------------------------------------------------------------

setup_seerr() {
  if ! has_profile seerr; then
    log "seerr disabled, skipping"
    return
  fi

  local base="http://127.0.0.1:$SEERR_PORT"
  wait_http "$base/api/v1/settings/public" seerr 90 || return

  local initialized
  initialized="$(curl --noproxy '*' -fsS "$base/api/v1/settings/public" | jq -r '.initialized // false' || echo false)"
  if [[ "$initialized" == "true" ]]; then
    log "seerr already initialized, skipping"
    return
  fi

  local jar code
  jar="$(mktemp)"

  log "seerr: signing in to Jellyfin as $ADMIN_USER"
  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -c "$jar" -b "$jar" -X POST \
    -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg u "$ADMIN_USER" --arg p "$ADMIN_PASS" \
      '{username:$u,password:$p,hostname:"jellyfin",port:8096,useSsl:false,urlBase:"",serverType:2}')" \
    "$base/api/v1/auth/jellyfin")"
  if [[ "$code" != "200" ]]; then
    warn "seerr: Jellyfin sign-in failed (HTTP $code); complete the wizard at http://localhost:$SEERR_PORT"
    rm -f "$jar"
    return
  fi

  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -b "$jar" \
    -X POST "$base/api/v1/settings/initialize")"
  [[ "$code" == "200" ]] || warn "seerr: initialize returned HTTP $code"

  if [[ -n "$SONARR_KEY" ]]; then
    local test pid pname dir lang payload
    test="$(curl --noproxy '*' -fsS -b "$jar" -X POST -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg k "$SONARR_KEY" '{hostname:"sonarr",port:8989,apiKey:$k,useSsl:false,baseUrl:""}')" \
      "$base/api/v1/settings/sonarr/test" || true)"
    if [[ -n "$test" ]]; then
      pid="$(jq -r 'first(.profiles[]?.id) // empty' <<< "$test")"
      pname="$(jq -r 'first(.profiles[]?.name) // empty' <<< "$test")"
      dir="$(jq -r 'first(.rootFolders[]?.path) // empty' <<< "$test")"
      lang="$(jq -r 'first(.languageProfiles[]?.id) // empty' <<< "$test")"
      if [[ -n "$pid" && -n "$dir" ]]; then
        payload="$(jq -cn --arg k "$SONARR_KEY" --argjson pid "$pid" --arg pname "$pname" \
          --arg dir "$dir" --arg lang "$lang" '{
            name:"Sonarr",hostname:"sonarr",port:8989,apiKey:$k,useSsl:false,baseUrl:"",
            activeProfileId:$pid,activeProfileName:$pname,activeDirectory:$dir,
            seriesType:"standard",animeSeriesType:"standard",tags:[],animeTags:[],
            is4k:false,isDefault:true,enableSeasonFolders:true,externalUrl:"",
            syncEnabled:true,preventSearch:false,tagRequests:false,monitorNewItems:"all"
          } + (if $lang != "" then {activeLanguageProfileId:($lang|tonumber)} else {} end)')"
        code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -b "$jar" \
          -X POST -H 'Content-Type: application/json' -d "$payload" \
          "$base/api/v1/settings/sonarr")"
        log "seerr: Sonarr configured (HTTP $code)"
      else
        warn "seerr: could not read Sonarr profiles/root folders"
      fi
    else
      warn "seerr: Sonarr test failed"
    fi
  fi

  if [[ -n "$RADARR_KEY" ]]; then
    local test pid pname dir payload
    test="$(curl --noproxy '*' -fsS -b "$jar" -X POST -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg k "$RADARR_KEY" '{hostname:"radarr",port:7878,apiKey:$k,useSsl:false,baseUrl:""}')" \
      "$base/api/v1/settings/radarr/test" || true)"
    if [[ -n "$test" ]]; then
      pid="$(jq -r 'first(.profiles[]?.id) // empty' <<< "$test")"
      pname="$(jq -r 'first(.profiles[]?.name) // empty' <<< "$test")"
      dir="$(jq -r 'first(.rootFolders[]?.path) // empty' <<< "$test")"
      if [[ -n "$pid" && -n "$dir" ]]; then
        payload="$(jq -cn --arg k "$RADARR_KEY" --argjson pid "$pid" --arg pname "$pname" \
          --arg dir "$dir" '{
            name:"Radarr",hostname:"radarr",port:7878,apiKey:$k,useSsl:false,baseUrl:"",
            activeProfileId:$pid,activeProfileName:$pname,activeDirectory:$dir,
            is4k:false,minimumAvailability:"released",tags:[],isDefault:true,
            externalUrl:"",syncEnabled:true,preventSearch:false,tagRequests:false
          }')"
        code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -b "$jar" \
          -X POST -H 'Content-Type: application/json' -d "$payload" \
          "$base/api/v1/settings/radarr")"
        log "seerr: Radarr configured (HTTP $code)"
      else
        warn "seerr: could not read Radarr profiles/root folders"
      fi
    else
      warn "seerr: Radarr test failed"
    fi
  fi

  local libs
  libs="$(curl --noproxy '*' -sS -b "$jar" -X POST "$base/api/v1/settings/jellyfin/library/sync" || true)"
  if [[ -n "$libs" ]]; then
    local id name
    while IFS=$'\t' read -r id name; do
      [[ -n "$id" ]] || continue
      case "$name" in
        TV|Movies)
          code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -b "$jar" \
            -X PUT -H 'Content-Type: application/json' -d '{"enabled":true}' \
            "$base/api/v1/settings/jellyfin/library/$id")"
          log "seerr: enabled $name library (HTTP $code)"
          ;;
      esac
    done < <(jq -r '.[] | [.id, .name] | @tsv' <<< "$libs" 2>/dev/null || true)
  fi

  code="$(curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -b "$jar" \
    -X POST -H 'Content-Type: application/json' -d '{"applicationTitle":"HTPC"}' \
    "$base/api/v1/settings/main")"
  log "seerr: configured (HTTP $code)"

  rm -f "$jar"
}

# --- Entrypoint ------------------------------------------------------------

if [[ "${1:-}" == "--prepare" ]]; then
  ensure_dirs
  exit 0
fi

echo "Configuring service connections..."
ensure_dirs
setup_qbittorrent
setup_sabnzbd
setup_arr sonarr "$SONARR_PORT" tvCategory tv /data/media/tv
setup_arr radarr "$RADARR_PORT" movieCategory movies /data/media/movies
setup_prowlarr
setup_bazarr
setup_jellyfin
setup_seerr
echo "Connections configured."
exit 0
