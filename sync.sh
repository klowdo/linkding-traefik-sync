#!/bin/bash
set -euo pipefail

LINKDING_URL="${LINKDING_URL:?LINKDING_URL is required}"
LINKDING_TOKEN="${LINKDING_TOKEN:?LINKDING_TOKEN is required}"
TRAEFIK_API_URL="${TRAEFIK_API_URL:?TRAEFIK_API_URL is required}"
SYNC_INTERVAL="${SYNC_INTERVAL:-300}"
SKIP_PATTERN="${SKIP_PATTERN:-}"
SYNC_DRY_RUN="${SYNC_DRY_RUN:-false}"
BOOKMARK_TAGS="${BOOKMARK_TAGS:-traefik,home-lab}"
HEALTH_FILE="${HEALTH_FILE:-/tmp/healthy}"

shutdown=false

log() {
    echo "[$(date -Iseconds)] $*"
}

cleanup() {
    shutdown=true
    log "Shutting down gracefully..."
    rm -f "$HEALTH_FILE"
    exit 0
}

trap cleanup SIGTERM SIGINT

get_traefik_routers() {
    curl -sf "${TRAEFIK_API_URL}/api/http/routers" | jq -r '
        .[] | select(.status == "enabled") |
        .rule | capture("Host\\(`(?<host>[^`]+)`\\)") | .host
    ' 2>/dev/null | sort -u || echo ""
}

get_existing_bookmarks() {
    local page=1
    local all_urls=""

    while true; do
        local response
        local first_tag="${BOOKMARK_TAGS%%,*}"
        response=$(curl -sf -H "Authorization: Token ${LINKDING_TOKEN}" \
            "${LINKDING_URL}/api/bookmarks/?q=%23${first_tag}&limit=100&offset=$(( (page - 1) * 100 ))" 2>/dev/null) || break

        local urls
        urls=$(echo "$response" | jq -r '.results[].url' 2>/dev/null) || break

        [[ -z "$urls" ]] && break

        all_urls="${all_urls}${urls}"$'\n'

        local next
        next=$(echo "$response" | jq -r '.next' 2>/dev/null)
        [[ "$next" == "null" || -z "$next" ]] && break

        page=$((page + 1))
    done

    echo "$all_urls" | sort -u
}

get_bookmark_title() {
    local host="$1"
    local title="$host"

    local containers
    containers=$(curl -sf --unix-socket /var/run/docker.sock \
        "http://localhost/containers/json" 2>/dev/null) || { echo "$title"; return; }

    local container_title
    container_title=$(echo "$containers" | jq -r --arg host "$host" '
        .[] | select(.Labels["traefik.http.routers." + (.Labels | keys[] | select(startswith("traefik.http.routers.") and endswith(".rule")) | split(".")[3]) + ".rule"] | contains($host)) |
        .Labels["homepage.name"] // .Labels["traefik.http.services." + (.Labels | keys[] | select(startswith("traefik.http.services.") and endswith(".loadbalancer.server.port")) | split(".")[3]) + ".loadbalancer.server.port"] // empty
    ' 2>/dev/null | head -1)

    if [[ -n "$container_title" ]]; then
        title="$container_title"
    else
        container_title=$(echo "$containers" | jq -r --arg host "$host" '
            .[] | select(.Labels | to_entries[] | select(.key | contains("traefik")) | .value | contains($host)) |
            .Labels["homepage.name"] // .Names[0]
        ' 2>/dev/null | head -1 | sed 's|^/||')

        [[ -n "$container_title" ]] && title="$container_title"
    fi

    echo "$title"
}

add_bookmark() {
    local url="$1"
    local title="$2"

    if [[ "$SYNC_DRY_RUN" == "true" ]]; then
        log "[DRY RUN] Would add bookmark: $url (title: $title)"
        return 0
    fi

    local tags_json
    tags_json=$(echo "$BOOKMARK_TAGS" | tr ',' '\n' | jq -R . | jq -s .)

    if curl -sf -X POST \
        -H "Authorization: Token ${LINKDING_TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$(jq -n --arg url "$url" --arg title "$title" --argjson tags "$tags_json" \
            '{url: $url, title: $title, tag_names: $tags}')" \
        "${LINKDING_URL}/api/bookmarks/" >/dev/null 2>&1; then
        log "Added bookmark: $url (title: $title)"
        return 0
    else
        log "Failed to add bookmark: $url"
        return 1
    fi
}

should_skip() {
    local host="$1"

    [[ -z "$SKIP_PATTERN" ]] && return 1

    if echo "$host" | grep -qE "$SKIP_PATTERN"; then
        log "Skipping host (matches SKIP_PATTERN): $host"
        return 0
    fi

    return 1
}

sync_bookmarks() {
    log "Starting sync..."

    local hosts
    hosts=$(get_traefik_routers)

    if [[ -z "$hosts" ]]; then
        log "No hosts found from Traefik API"
        return 1
    fi

    local existing
    existing=$(get_existing_bookmarks)

    local added=0
    local skipped=0

    while IFS= read -r host; do
        [[ -z "$host" ]] && continue

        if should_skip "$host"; then
            skipped=$((skipped + 1))
            continue
        fi

        local url="https://${host}"

        if echo "$existing" | grep -qF "$url"; then
            continue
        fi

        local title
        title=$(get_bookmark_title "$host")

        if add_bookmark "$url" "$title"; then
            added=$((added + 1))
        fi
    done <<< "$hosts"

    log "Sync complete: $added added, $skipped skipped"
    touch "$HEALTH_FILE"
}

main() {
    log "Linkding-Traefik Sync starting..."
    log "Traefik API: $TRAEFIK_API_URL"
    log "Linkding URL: $LINKDING_URL"
    log "Sync interval: ${SYNC_INTERVAL}s"
    log "Bookmark tags: $BOOKMARK_TAGS"
    [[ -n "$SKIP_PATTERN" ]] && log "Skip pattern: $SKIP_PATTERN"
    [[ "$SYNC_DRY_RUN" == "true" ]] && log "DRY RUN MODE ENABLED"

    while [[ "$shutdown" == "false" ]]; do
        sync_bookmarks || log "Sync failed, will retry..."

        local waited=0
        while [[ "$shutdown" == "false" && $waited -lt $SYNC_INTERVAL ]]; do
            sleep 1
            waited=$((waited + 1))
        done
    done
}

main
