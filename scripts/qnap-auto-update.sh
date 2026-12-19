#!/bin/sh
PATH=/share/CACHEDEV1_DATA/.qpkg/container-station/bin:/opt/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}
export PATH
set -eu
umask 077
cd /share/Container/ezbookkeeping
case "${1:-}" in
    --dry-run) dry=1 ;;
    '') dry=0 ;;
    *) exit 2 ;;
esac
image=ghcr.io/hellojasoncao/ezbookkeeping
service=${SERVICE:-ezbookkeeping}
db=data/ezbookkeeping.db
base=backup/auto-update
if [ "$dry" = 0 ]; then exec >>auto-update.log 2>&1; fi
log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
fail() { log "$*"; exit 1; }
has() { command -v "$1" >/dev/null 2>&1; }
mkdir .update.lock 2>/dev/null || fail 'locked'
trap 'rm -rf .update.lock' EXIT
trap 'exit 1' INT TERM HUP
compose() { docker compose -f docker-compose.yml "$@"; }
deploy() { docker compose -f docker-compose.yml -f .update.lock/image.yml "$@"; }
override() {
    printf 'services:\n  %s:\n    image: "%s"\n' "$service" "$1" > .update.lock/image.yml
}
case "$service" in ''|*[!A-Za-z0-9_.-]*) fail 'invalid service';; esac
has docker || fail 'docker unavailable'
cid=$(compose ps -q "$service")
[ -n "$cid" ] || fail 'no running service'
old=$(docker inspect -f '{{.Image}}' "$cid")
refs=$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$old")
log "current $old $refs"

# Python handles both TLS and JSON when either curl or jq is unavailable.
if has curl && has jq; then
    remote() {
        token=$(curl -fs --max-time 20 'https://ghcr.io/token?service=ghcr.io&scope=repository:hellojasoncao/ezbookkeeping:pull' | jq -er '.token|select(length>0)')
        curl -fs --max-time 30 -D .update.lock/header -H "Authorization: Bearer $token" \
          -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
          "https://ghcr.io/v2/hellojasoncao/ezbookkeeping/manifests/$1" -o .update.lock/body
        root=$(awk 'tolower($1)=="docker-content-digest:" {print $2}' .update.lock/header | tr -d '\r')
        arch=$(jq -er --arg root "$root" 'if .manifests then first(.manifests[] | select(.platform.os=="linux" and .platform.architecture=="amd64").digest) elif .config.digest then $root else error("manifest") end' .update.lock/body)
        printf '%s %s\n' "$root" "$arch"
    }
    probe() { [ "$(curl -s --max-time 3 -o /dev/null -w '%{http_code}' "$1")" = 200 ]; }
elif has python3; then
    remote() {
        python3 - "$1" <<'PY'
import sys,json,urllib.request as http
base='https://ghcr.io/'
repo='hellojasoncao/ezbookkeeping'
token=json.load(http.urlopen(base+'token?service=ghcr.io&scope=repository:'+repo+':pull',timeout=20))['token']
accept='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
r=http.urlopen(http.Request(base+'v2/'+repo+'/manifests/'+sys.argv[1],headers={'Accept':accept,'Authorization':'Bearer '+token}),timeout=30)
root=r.headers['Docker-Content-Digest']
data=json.load(r)
if 'manifests' in data:
    child=next(m['digest'] for m in data['manifests'] if m['platform']['os']=='linux' and m['platform']['architecture']=='amd64')
else:
    child=root if data['config']['digest'] else ''
print(root,child)
PY
    }
    probe() { python3 -c 'import urllib.request,sys; r=urllib.request.urlopen(sys.argv[1],timeout=3); sys.exit(r.status!=200 or r.url!=sys.argv[1])' "$1" 2>/dev/null; }
else
    fail 'install curl + jq or python3'
fi
valid() { printf '%s\n' "$1" | grep -Eq '^sha256:[a-f0-9]{64}$'; }
remote latest >.update.lock/latest
read -r root target <.update.lock/latest
valid "$root" && valid "$target" || fail 'invalid digest'
log "linux/amd64 $target"
for ref in $refs; do
    case "$ref" in
        "$image@$root"|"$image@$target") log unchanged; exit 0 ;;
        "$image@"*)
            # A previous index may still point to the same amd64 manifest.
            remote "${ref#*@}" >.update.lock/local
            if grep -Fxq "${ref#*@} $target" .update.lock/local; then log unchanged; exit 0; fi ;;
    esac
done
log 'digest changed or unrecorded'
[ "$dry" = 0 ] || exit 0
[ ! -f failed.digest ] || [ "$(cat failed.digest)" != "$target" ] || fail 'quarantined digest'
health() {
    deadline=$(( $(date +%s) + 120 ))
    good=0
    while [ "$(( $(date +%s) + 3 ))" -lt "$deadline" ]; do
        running=$(compose ps -q "$service") || running=''
        state=$(docker inspect -f '{{.Image}} {{.State.Running}} {{.RestartCount}}' "$running" 2>/dev/null) || state=''
        if [ "$state" = "$1 true 0" ] && probe http://127.0.0.1:18080/server_settings.js; then
            good=$((good + 1))
            if [ "$good" -ge 3 ]; then return 0; fi
        else
            good=0
        fi
        if [ "$(( $(date +%s) + 5 ))" -ge "$deadline" ]; then break; fi
        sleep 5
    done
    return 1
}
[ -s "$db" ] || fail 'missing db'
[ "$(docker inspect -f '{{.State.Running}}' "$cid")" = true ] && probe http://127.0.0.1:18080/server_settings.js || fail 'old service unhealthy'
stamp=$(date '+%Y%m%d-%H%M%S')
dir=$base/$stamp
mkdir -p "$base" backup/quarantine
mkdir "$dir"
printf '%s\n' "$old" "$refs" "$target" >"$dir/state"
docker tag "$old" ezbookkeeping-rollback:previous
backup_db() {
    if has sqlite3; then
        sqlite3 "$db" ".backup '$PWD/$dir/ezbookkeeping.db'"
        [ "$(sqlite3 "$dir/ezbookkeeping.db" 'PRAGMA integrity_check;')" = ok ]
        chown "$(stat -c '%u:%g' "$db")" "$dir/ezbookkeeping.db"
        chmod "$(stat -c '%a' "$db")" "$dir/ezbookkeeping.db"
    else
        for file in "$db" "$db-wal" "$db-shm" "$db-journal"; do
            [ -f "$file" ] || continue
            cp -p "$file" "$dir/"
            cmp "$file" "$dir/${file##*/}"
        done
    fi
    [ -s "$dir/ezbookkeeping.db" ]
    touch "$dir/verified"
}
override "$image@$target"
compose stop "$service"
trap 'docker start "$cid" >/dev/null || log "restart failed"; rm -rf .update.lock' EXIT
if [ "$(docker inspect -f '{{.State.Running}}' "$cid")" != false ]; then
    fail 'stop failed'
fi
log 'starting database backup'
backup_db
trap 'rm -rf .update.lock' EXIT
if [ ! -f "$dir/verified" ]; then
    docker start "$cid"
    fail 'backup failed'
fi
if ! deploy pull "$service"; then
    docker start "$cid"
    fail 'pull failed'
fi
new=$(docker image inspect -f '{{.Id}}' "$image@$target") || { docker start "$cid"; fail 'missing image'; }
if deploy up -d --no-deps --pull never "$service" && health "$new"; then
    log "healthy $new"
    printf '%s\n' "$target" > current.digest
    count=0
    printf '%s\n' "$base"/????????-??????/verified | LC_ALL=C sort -r >.update.lock/markers
    while IFS= read -r marker; do
        count=$((count+1))
        if [ "$count" -gt 10 ]; then rm -rf "${marker%/verified}"; fi
    done <.update.lock/markers
    exit 0
fi
log 'deployment failed, rolling back'
compose stop "$service"
remaining=$(compose ps -q "$service")
[ -z "$remaining" ] || fail 'service still running'
bad=backup/quarantine/$stamp
mkdir "$bad"
printf '%s\n' "$target" > failed.digest
for file in "$db" "$db-wal" "$db-shm" "$db-journal"; do
    if [ -f "$file" ]; then mv "$file" "$bad/"; fi
done
cp -p "$dir"/ezbookkeeping.db* data/
[ -s "$db" ] || fail 'restore failed'
override ezbookkeeping-rollback:previous
deploy up -d --no-deps --pull never "$service"
health "$old" || fail 'rollback unhealthy'
fail 'previous image and database restored'
