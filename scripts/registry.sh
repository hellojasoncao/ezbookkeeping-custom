#!/usr/bin/env bash
set -euo pipefail
repo=${IMAGE#ghcr.io/}
root=https://ghcr.io/v2/$repo
auth=$(curl -fsS -u "$GITHUB_ACTOR:$GH_TOKEN" "https://ghcr.io/token?service=ghcr.io&scope=repository:$repo:pull" | jq -er '.token | select(length>0)')
accept='application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
manifest() {
    local code
    code=$(curl -sS -H "Authorization: Bearer $auth" -H "Accept: $accept" -o "$tmp/image" -w '%{http_code}' "$root/manifests/$1")
    case "$code" in
        200) digest=sha256:$(sha256sum "$tmp/image" | cut -d' ' -f1) ;;
        404) jq -e '.errors[0].code | .=="MANIFEST_UNKNOWN" or .=="NAME_UNKNOWN"' "$tmp/image" >/dev/null
             digest= ;;
        *) echo "Manifest HTTP $code" >&2; exit 1 ;;
    esac
}
manifest latest
current=0.0.0
latest=$digest
if [[ -n $latest ]]; then
    if jq -e '.manifests' "$tmp/image" >/dev/null; then
        child=$(jq -er 'first(.manifests[]|select(.platform.os=="linux" and .platform.architecture=="amd64").digest)' "$tmp/image")
        manifest "$child"
        [[ $digest == "$child" ]]
    fi
    config=$(jq -er '.config.digest | select(test("^sha256:[a-f0-9]{64}$"))' "$tmp/image")
    curl -fsSL -H "Authorization: Bearer $auth" "$root/blobs/$config" -o "$tmp/config"
    current=$(jq -er '.config.Labels["org.opencontainers.image.version"]' "$tmp/config")
    current=${current#v}
    [[ $current =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
fi
promote=false
if [[ $(printf '%s\n' "$current" "$VERSION" | sort -V | tail -1) == "$VERSION" ]]; then promote=true; fi
if [[ $1 == check ]]; then
    manifest "$VERSION"
    numeric=$digest
    manifest "v$VERSION"
    if [[ -n $numeric && $numeric == "$digest" && $FORCE != true && ( $promote == false || $latest == "$numeric" ) ]]; then
        echo 'build=false' >> "$GITHUB_OUTPUT"
    else
        echo 'build=true' >> "$GITHUB_OUTPUT"
    fi
    exit 0
fi
candidate=candidate-$VERSION-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT
docker tag ezbk:local "$IMAGE:$candidate"
docker push "$IMAGE:$candidate" | tee "$tmp/push"
expected=$(sed -nE 's/.*digest: (sha256:[a-f0-9]{64}).*/\1/p' "$tmp/push")
manifest "$candidate"
[[ -n $expected && $digest == "$expected" ]]
for tag in "v$VERSION" "$VERSION"; do
    docker tag ezbk:local "$IMAGE:$tag"
    docker push "$IMAGE:$tag"
    manifest "$tag"
    [[ $digest == "$expected" ]]
done
if [[ $promote == true ]]; then
    manifest latest
    [[ $digest == "$latest" ]]
    docker tag ezbk:local "$IMAGE:latest"
    docker push "$IMAGE:latest"
fi
