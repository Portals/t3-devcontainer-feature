#!/usr/bin/env bash
set -euo pipefail
requested=${1:?Version or release channel required}
output=${2:?Manifest output path required, or - for standard output}
installed=${3:-}
[[ "$requested" == stable || "$requested" == latest || "$requested" == nightly || "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.-]+)?$ ]] || {
    echo 'Use stable, nightly, or an exact T3 version.' >&2
    exit 1
}
emit() { if [[ "$output" == - ]]; then cat; else cat > "$output"; fi; }
fetch() {
    curl --fail --show-error --silent --location --retry 2 --max-time 60 \
        --header 'User-Agent: t3-devcontainer-feature' "$1" || {
        echo "Could not fetch release metadata: $1" >&2
        return 1
    }
}
use_cached() {
    local requested=$1 cached
    cached="${T3CODE_HOME:-/var/lib/t3-code}/runtime/versions/$requested/.resolved-version.json"
    if [[ ! -r "$cached" && -r /usr/local/share/t3-code/versions.json ]] &&
        jq -e --arg version "$requested" '.t3 == $version' /usr/local/share/t3-code/versions.json >/dev/null; then
        cached=/usr/local/share/t3-code/versions.json
    fi
    if [[ "$requested" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.-]+)?$ && -r "$cached" ]] &&
        jq -e --arg version "$requested" '
            try (. as $manifest |
                .t3 == $version and
                (.browser | test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$")) and
                (.source | test("^https://raw\\.githubusercontent\\.com/pingdotgg/t3code/[a-f0-9]{40}/apps/server/src/preview/PreviewBrowser\\.ts$")) and
                all(["linux-arm64", "linux-x64"][];
                    . as $key | $manifest.t3Archives[$key] |
                    .url == ("https://github.com/pingdotgg/t3code/releases/download/v" + $version + "/t3-" + $version + "-" + $key + ".tar.gz") and
                    (.sha256 | test("^[a-f0-9]{64}$")) and (.bytes | type == "number" and . > 0)) and
                all(["linux-arm64", "linux64"][];
                    . as $key | $manifest.archives[$key] |
                    (.sha256 | test("^[a-f0-9]{64}$")) and (.bytes | type == "number" and . > 0))) catch false
        ' "$cached" >/dev/null; then
        emit < "$cached"
        printf 'Resolved cached T3 %s\n' "$requested" >&2
        return 0
    fi
    return 1
}
if use_cached "$requested"; then exit 0; fi
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
repository=https://github.com/pingdotgg/t3code
digest_source=github-api
# Stay in the caller's process group and drop its update lock, so a cancelled update leaves nothing behind.
list_tags() {
    GIT_TERMINAL_PROMPT=0 timeout --foreground 60 git -C / -c credential.helper= ls-remote "$repository" "$@" 7>&-
}
# Save a response and print its HTTP status. Fails only when there was no response.
request() {
    local output=$1
    shift
    curl --show-error --silent --location --retry 2 --retry-max-time 60 --max-time 60 \
        --header 'User-Agent: t3-devcontainer-feature' --output "$output" --write-out '%{http_code}' "$@"
}
is_older() {
    [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | sed -n 1p)" == "$1" ]]
}
# Print API-shaped metadata for one release, using its published checksums instead of the API digest.
# Status 44 means the release or a Linux archive is not published. Anything else is a real failure.
release_from_checksums() {
    local version=$1 base="$repository/releases/download/v$1" architecture name sha bytes status assets='[]'
    status=$(request "$temporary/SHA256SUMS" "$base/SHA256SUMS") || return 1
    [[ "$status" != 404 ]] || return 44
    if [[ "$status" != 200 ]] || ! awk '!/^[a-f0-9]+ [ *][^ ]+$/ || length($1) != 64 { bad = 1 } END { exit bad || NR == 0 }' "$temporary/SHA256SUMS"; then
        echo "Could not read the published checksums for T3 $version (HTTP $status)." >&2
        return 1
    fi
    for architecture in linux-arm64 linux-x64; do
        name="t3-$version-$architecture.tar.gz"
        sha=$(awk -v name="$name" '{ file = $2; sub(/^\*/, "", file); if (file == name) print $1 }' "$temporary/SHA256SUMS")
        [[ -n "$sha" ]] || return 44
        status=$(request "$temporary/headers" --head "$base/$name") || return 1
        [[ "$status" != 404 ]] || return 44
        bytes=$(tr -d '\r' < "$temporary/headers" | awk 'tolower($1) == "content-length:" { bytes = $2 } END { print bytes }')
        if [[ "$status" != 200 || ! "$sha" =~ ^[a-f0-9]{64}$ || ! "$bytes" =~ ^[1-9][0-9]*$ ]]; then
            echo "Could not read the release archive $name (HTTP $status)." >&2
            return 1
        fi
        assets=$(jq -c --arg name "$name" --arg sha "$sha" --arg url "$base/$name" --argjson bytes "$bytes" \
            '. + [{name:$name, digest:("sha256:" + $sha), browser_download_url:$url, size:$bytes}]' <<<"$assets") || return 1
    done
    jq -n --arg tag "v$version" --argjson assets "$assets" '{tag_name:$tag, target_commitish:"", assets:$assets}'
}
# Status 45 means every available nightly is older than the installed one.
release_without_api() {
    local tags tag latest result
    case "$requested" in
        stable|latest)
            latest=$(curl --fail --show-error --silent --retry 2 --retry-max-time 60 --max-time 60 --output /dev/null \
                --write-out '%{redirect_url}' "$repository/releases/latest") || return 1
            tags=${latest#"$repository/releases/tag/"} ;;
        nightly)
            # A new tag can precede its uploaded archives, so consider the newest few.
            tags=$(list_tags 'refs/tags/v*-nightly.*') || return 1
            tags=$(sed -nE 's|^[a-f0-9]+[[:space:]]+refs/tags/(v[^^]+)$|\1|p' <<<"$tags" | sort -rV | sed -n '1,5p') ;;
        *) tags="v$requested" ;;
    esac
    for tag in $tags; do
        [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.-]+)?$ ]] || continue
        if [[ "$requested" == nightly && "$installed" == *-nightly.* ]] && is_older "${tag#v}" "$installed"; then return 45; fi
        result=0
        release_from_checksums "${tag#v}" || result=$?
        [[ "$result" == 44 ]] || return "$result"
    done
    echo 'No complete matching T3 release found.' >&2
    return 1
}
# Answer with the installed nightly when the newest available one is older.
keep_installed() {
    echo "Keeping T3 $installed; no newer nightly is available." >&2
    if use_cached "$installed"; then exit 0; fi
    requested=$installed
    digest_source=release-checksums
    release=$(release_from_checksums "$installed") || exit 1
}
filter=.
case "$requested" in
    stable|latest) endpoint=/latest ;;
    nightly)
        endpoint='?per_page=20'
        filter='[.[] | select(.draft == false and .prerelease == true and (.tag_name | contains("-nightly."))) |
             select(any(.assets[]; (.name | endswith("-linux-arm64.tar.gz")) and ((.digest // "") | test("^sha256:[a-f0-9]{64}$"))) and
                    any(.assets[]; (.name | endswith("-linux-x64.tar.gz")) and ((.digest // "") | test("^sha256:[a-f0-9]{64}$"))))][0]'
        ;;
    *) endpoint="/tags/v$requested" ;;
esac
status=$(request "$temporary/api.json" "https://api.github.com/repos/pingdotgg/t3code/releases$endpoint")
case "$status" in
    200)
        release=$(jq -e "$filter" "$temporary/api.json")
        if [[ "$requested" == nightly && "$installed" == *-nightly.* ]] &&
            is_older "$(jq -r '.tag_name | ltrimstr("v")' <<<"$release")" "$installed"; then
            keep_installed
        fi ;;
    403|429)
        echo 'GitHub API refused the request (usually its rate limit); using the published release checksums instead.' >&2
        digest_source=release-checksums
        result=0
        release=$(release_without_api) || result=$?
        if [[ "$result" == 45 ]]; then
            keep_installed
        elif [[ "$result" != 0 ]]; then
            exit 1
        fi ;;
    *) echo "Could not fetch release metadata (HTTP $status)." >&2; exit 1 ;;
esac
version=$(jq -er '.tag_name | ltrimstr("v")' <<<"$release")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.-]+)?$ ]]
if [[ "$requested" != stable && "$requested" != latest && "$requested" != nightly && "$version" != "$requested" ]]; then
    echo 'Release returned a different T3 version.' >&2
    exit 1
fi
native_archive() {
    jq -e --arg name "t3-$version-$1.tar.gz" '
        .assets[] | select(.name == $name) |
        select(.digest | test("^sha256:[a-f0-9]{64}$")) |
        {url:.browser_download_url, sha256:(.digest | ltrimstr("sha256:")), bytes:.size}' <<<"$release"
}
arm=$(native_archive linux-arm64)
x64=$(native_archive linux-x64)
commit=$(jq -r '.target_commitish' <<<"$release")
if [[ ! "$commit" =~ ^[a-f0-9]{40}$ ]]; then
    # An annotated tag is followed by its peeled ^{} entry, which names the commit.
    commit=$(list_tags "refs/tags/v$version" "refs/tags/v$version^{}" | awk 'END { print $1 }')
fi
[[ "$commit" =~ ^[a-f0-9]{40}$ ]]
source_url="https://raw.githubusercontent.com/pingdotgg/t3code/$commit/apps/server/src/preview/PreviewBrowser.ts"
fetch "$source_url" > "$temporary/browser.ts"
browser=$(sed -nE 's/^(export )?const VERSION = "([0-9.]+)";$/\2/p' "$temporary/browser.ts")
[[ "$browser" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo 'The T3 release uses an unsupported browser manifest format.' >&2
    exit 1
}
browser_archive() {
    awk -v platform="$1" '
        $0 ~ "^  (" platform "|\"" platform "\"): \\{" { inside = 1; next }
        inside && /^  },/ { exit }
        inside && /bytes:/ { value = $0; gsub(/[^0-9]/, "", value); print value }
        inside && /sha256:/ { split($0, fields, "\""); print fields[2] }
    ' "$temporary/browser.ts"
}
mapfile -t browser_x64 < <(browser_archive linux64)
mapfile -t browser_arm < <(browser_archive linux-arm64)
[[ "${#browser_x64[@]}" == 2 && "${#browser_arm[@]}" == 2 ]]
for digest in "${browser_x64[1]}" "${browser_arm[1]}"; do
    [[ "$digest" =~ ^[a-f0-9]{64}$ ]]
done
for bytes in "${browser_x64[0]}" "${browser_arm[0]}"; do
    [[ "$bytes" =~ ^[1-9][0-9]+$ ]]
done
jq -n --arg t3 "$version" --arg browser "$browser" --arg source "$source_url" --arg digestSource "$digest_source" \
    --argjson arm "$arm" --argjson x64 "$x64" \
    --argjson arm_bytes "${browser_arm[0]}" --arg arm_sha "${browser_arm[1]}" \
    --argjson x64_bytes "${browser_x64[0]}" --arg x64_sha "${browser_x64[1]}" \
    '{t3:$t3, browser:$browser, source:$source, digestSource:$digestSource,
      t3Archives:{"linux-arm64":$arm,"linux-x64":$x64},
      archives:{"linux-arm64":{bytes:$arm_bytes,sha256:$arm_sha},linux64:{bytes:$x64_bytes,sha256:$x64_sha}}}' | emit
printf 'Resolved T3 %s and browser %s\n' "$version" "$browser" >&2
