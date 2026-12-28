#!/usr/bin/env bash
# Runs in a disposable test container. Checks release lookup when GitHub refuses API requests, first
# against fixed release fixtures and then by installing the image's own T3 version for real.
set -euo pipefail
support=${1:-/usr/local/share/t3-code}
root=$(mktemp -d /tmp/t3-resolve-fallback-XXXXXX)
fixtures="$root/fixtures"
mkdir "$root/bin" "$root/live" "$fixtures"
# Ignore the image's own manifest so that every lookup here goes to the network or the fixtures.
sed 's|/usr/local/share/t3-code/versions.json|/nonexistent/versions.json|g' "$support/resolve-version.sh" > "$root/resolver.sh"
export T3CODE_HOME="$root/state"

real=$(command -v curl)
cat > "$root/live/curl" <<SHIM
#!/usr/bin/env bash
for argument in "\$@"; do
    if [[ "\$argument" == https://api.github.com/* ]]; then printf 403; exit 0; fi
done
exec "$real" "\$@"
SHIM
cat > "$root/bin/curl" <<'SHIM'
#!/usr/bin/env bash
output=/dev/stdout format='' url='' head='' fail=''
while (( $# )); do
    case "$1" in
        --output|-o) output=$2; shift ;;
        --write-out) format=$2; shift ;;
        --retry|--retry-max-time|--max-time|--header) shift ;;
        --head) head=.head ;;
        --fail) fail=1 ;;
        https://*) url=$1 ;;
    esac
    shift
done
file="$FIXTURES/$(printf '%s' "$url" | tr -c 'A-Za-z0-9.-' _)$head"
status=404
if [[ -r "$file.status" ]]; then status=$(cat "$file.status"); fi
if [[ "$status" == timeout ]]; then echo 'curl: (28) Operation timed out' >&2; exit 28; fi
if [[ -n "$fail" && "$status" -ge 400 ]]; then exit 22; fi
if [[ -r "$file.body" ]]; then cat "$file.body" > "$output"; fi
case "$format" in
    '%{http_code}') printf '%s' "$status" ;;
    '%{redirect_url}') cat "$file.redirect" ;;
esac
SHIM
cat > "$root/bin/git" <<'SHIM'
#!/usr/bin/env bash
while IFS=$'\t' read -r sha ref; do
    for pattern in "$@"; do
        # shellcheck disable=SC2053
        if [[ "$ref" == $pattern ]]; then printf '%s\t%s\n' "$sha" "$ref"; fi
    done
done < "$FIXTURES/refs"
SHIM
chmod 0755 "$root/bin/curl" "$root/bin/git" "$root/live/curl"
export FIXTURES="$fixtures"

repository=https://github.com/pingdotgg/t3code
api=https://api.github.com/repos/pingdotgg/t3code/releases
sha_a=$(printf 'a%.0s' {1..64}) sha_b=$(printf 'b%.0s' {1..64})
commit_old=$(printf '1%.0s' {1..40}) commit_new=$(printf '2%.0s' {1..40}) tag_object=$(printf '3%.0s' {1..40})
old=1.2.9-nightly.20300101.900 new=1.2.10-nightly.20300102.1000 stable=1.2.8
put() { # URL SUFFIX STATUS; body on standard input
    local file
    file="$fixtures/$(printf '%s' "$1" | tr -c 'A-Za-z0-9.-' _)$2"
    printf '%s\n' "$3" > "$file.status"
    cat > "$file.body"
}
publish() { # VERSION COMMIT
    local base="$repository/releases/download/v$1" architecture
    printf '%s  t3-%s-linux-arm64.tar.gz\n%s  t3-%s-linux-x64.tar.gz\n' "$sha_a" "$1" "$sha_b" "$1" | put "$base/SHA256SUMS" '' 200
    for architecture in arm64 x64; do
        printf 'HTTP/2 302\r\ncontent-length: 0\r\n\r\nHTTP/2 200\r\nContent-Length: 1234\r\n\r\n' |
            put "$base/t3-$1-linux-$architecture.tar.gz" .head 200
    done
    put "https://raw.githubusercontent.com/pingdotgg/t3code/$2/apps/server/src/preview/PreviewBrowser.ts" '' 200 <<MANIFEST
export const VERSION = "150.0.1.2";
  linux64: {
    bytes: 1_000,
    sha256: "$sha_a",
  },
  "linux-arm64": {
    bytes: 2_000,
    sha256: "$sha_b",
  },
MANIFEST
}
reset() {
    # The newest tag is annotated, and sorts after the older one only when compared by version.
    printf '%s\t%s\n' "$commit_old" "refs/tags/v$old" "$tag_object" "refs/tags/v$new" "$commit_new" "refs/tags/v$new^{}" \
        "$commit_old" "refs/tags/v$stable" > "$fixtures/refs"
    publish "$old" "$commit_old"; publish "$new" "$commit_new"; publish "$stable" "$commit_old"
    printf '%s' "$repository/releases/tag/v$stable" > "$fixtures/$(printf '%s' "$repository/releases/latest" | tr -c 'A-Za-z0-9.-' _).redirect"
    printf '200\n' > "$fixtures/$(printf '%s' "$repository/releases/latest" | tr -c 'A-Za-z0-9.-' _).status"
    put "$api/latest" '' 403 < /dev/null
    put "$api?per_page=20" '' 429 < /dev/null
}
resolve() { PATH="$root/bin:$PATH" bash "$root/resolver.sh" "$1" - "${2:-}"; }
expect() { # NAME VERSION SELECTOR [INSTALLED]
    local name=$1 version=$2 found
    shift 2
    found=$(resolve "$@" 2>"$root/error.log") || { echo "FAIL: $name" >&2; cat "$root/error.log" >&2; exit 1; }
    jq -e --arg version "$version" '.t3 == $version and .digestSource == "release-checksums"' <<<"$found" >/dev/null || {
        echo "FAIL: $name: $found" >&2; exit 1;
    }
    echo "ok: $name"
}
refuse() { # NAME SELECTOR [INSTALLED]
    local name=$1 found
    shift
    if found=$(resolve "$@" 2>"$root/error.log"); then echo "FAIL: $name: resolved $found" >&2; exit 1; fi
    echo "ok: $name"
}
sums="$repository/releases/download/v$new/SHA256SUMS"
archive="$repository/releases/download/v$new/t3-$new-linux-x64.tar.gz"

reset; expect 'newest nightly by version order' "$new" nightly
resolve nightly 2>/dev/null | jq -e --arg commit "$commit_new" --arg a "$sha_a" --arg b "$sha_b" '
    (.source | contains($commit)) and .browser == "150.0.1.2" and
    .t3Archives["linux-arm64"].sha256 == $a and .t3Archives["linux-x64"].sha256 == $b and .t3Archives["linux-x64"].bytes == 1234' >/dev/null
echo 'ok: annotated tag, digests and sizes'
expect 'stable follows the latest release' "$stable" stable
expect 'upgrade from an older nightly' "$new" nightly "$old"
expect 'channel change from nightly to an older stable' "$stable" stable "$new"
put "$sums" '' 404 < /dev/null; expect 'unpublished newest nightly is skipped' "$old" nightly
refuse 'an installed newer nightly is not downgraded' nightly "$new"
reset; put "$archive" .head 404 < /dev/null; expect 'nightly without a Linux archive is skipped' "$old" nightly
expect 'installed older nightly stays current' "$old" nightly "$old"
for failure in timeout 500 503; do
    reset; put "$sums" '' "$failure" < /dev/null; refuse "checksums $failure is an error, not an older nightly" nightly
    reset; put "$archive" .head "$failure" < /dev/null; refuse "archive $failure is an error, not an older nightly" nightly
done
reset; put "$sums" '' 200 <<<'<html>Unicorn</html>'; refuse 'malformed checksums are an error, not an older nightly' nightly
reset; put "$sums" '' 200 < /dev/null; refuse 'empty checksums are an error, not an older nightly' nightly
for failure in timeout 401 404 500; do
    reset; put "$api/latest" '' "$failure" < /dev/null; refuse "API $failure does not use the fallback" stable
done

# The API path has the same protection.
reset
jq -n --arg tag "v$old" --arg a "$sha_a" --arg b "$sha_b" '[{tag_name:$tag, draft:false, prerelease:true, target_commitish:"", assets:[
    {name:($tag[1:] | "t3-\(.)-linux-arm64.tar.gz"), digest:("sha256:" + $a), size:1234, browser_download_url:"https://example.invalid/a"},
    {name:($tag[1:] | "t3-\(.)-linux-x64.tar.gz"), digest:("sha256:" + $b), size:1234, browser_download_url:"https://example.invalid/b"}]}]' |
    put "$api?per_page=20" '' 200
[[ "$(resolve nightly 2>/dev/null | jq -r '.t3 + " " + .digestSource')" == "$old github-api" ]]
[[ "$(resolve nightly "$new" 2>/dev/null | jq -r .t3)" == "$new" ]]
echo 'ok: an older nightly from the API does not replace a newer installed one'

# Keeping a newer installed nightly uses its cached manifest.
reset
mkdir -p "$T3CODE_HOME/runtime/versions/$new"
resolve nightly > "$T3CODE_HOME/runtime/versions/$new/.resolved-version.json" 2>/dev/null
put "$sums" '' 404 < /dev/null; expect 'a newer installed nightly is kept from its cached manifest' "$new" nightly "$new"

# The real release: identical metadata to the image's own manifest, then a full installation from it.
version=$(jq -r .t3 "$support/versions.json")
PATH="$root/live:$PATH" bash "$root/resolver.sh" "$version" "$root/live.json"
jq -e '.digestSource == "release-checksums"' "$root/live.json" >/dev/null
diff <(jq -S 'del(.digestSource)' "$root/live.json") <(jq -S 'del(.digestSource)' "$support/versions.json")
bash "$support/install-runtime.sh" "$root/installed/$version" "$root/live.json"
bash "$support/install-runtime.sh" --verify "$root/installed/$version" "$root/live.json"
case "$(uname -m)" in x86_64) architecture=linux-x64 ;; *) architecture=linux-arm64 ;; esac
jq -e --arg sha "$(jq -r --arg architecture "$architecture" '.t3Archives[$architecture].sha256' "$support/versions.json")" '
    .verification.digestSource == "release-checksums" and .verification.apiMatchesReleaseChecksum == false and
    .archive.apiExpectedSha256 == null and .archive.releaseChecksumSha256 == $sha' "$root/installed/$version/.install-receipt.json" >/dev/null
echo 'PASS: refused API requests resolve and install the right release, and failures never select an older one.'
