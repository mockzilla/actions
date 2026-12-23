#!/usr/bin/env bash
# Runs the shared helpers against a fake gh and curl. Needs jq, no network.
# Run via `bash shared/functions_test.sh`.
set -eo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "api repos/mockzilla/mockzilla/releases/latest") jq -r "$4" "$WORK/release.json" ;;
  "release download")
    [ "$3" = v1.2.3 ] || exit 1
    while [ $# -gt 1 ]; do
      [ "$1" = --output ] && cp "$WORK/served" "$2"
      shift
    done ;;
  *) exit 1 ;;
esac
GH
cat > "$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
echo '{"value":"id-token-1"}'
CURL
chmod +x "$work/bin/gh" "$work/bin/curl"

# run <script> runs it the way an action step does, with the helpers loaded.
run() {
  env WORK="$work" RUNNER_TEMP="$work" PATH="$work/bin:$PATH" \
    GITHUB_TOKEN=github-token BASIC_AUTH_PASSWORD='50%-off' EVENT=push REF=main DEFAULT_BRANCH=main \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN=request ACTIONS_ID_TOKEN_REQUEST_URL='https://example.test/?a=1' \
    bash --noprofile --norc -eo pipefail -c "source '$here/functions.sh'; $1" 2>&1
}

check() {
  if ! eval "$2"; then
    echo "functions_test: FAILED: $1"
    echo "$out"
    exit 1
  fi
}

# release <sha256> lists one CLI under that checksum.
release() {
  jq -n --arg digest "$1" \
    '{tag_name: "v1.2.3", assets: [{name: "mockzilla-v1.2.3-linux-amd64", digest: (if $digest == "" then null else $digest end)}]}' \
    > "$work/release.json"
}

printf '#!/bin/sh\necho the CLI ran\n' > "$work/served"
digest="sha256:$({ sha256sum "$work/served" 2>/dev/null || shasum -a 256 "$work/served"; } | cut -d' ' -f1)"

release "$digest"
out=$(run 'install_mockzilla; mockzilla') || true
check "the listed file installs" '[[ "$out" == *"the CLI ran"* ]]'

release ""
out=$(run 'install_mockzilla; mockzilla') && code=0 || code=$?
check "a file with no sha256 listed is refused" '[ "$code" = 1 ] && [[ "$out" == *"::error::"*"sha256"* && "$out" != *"the CLI ran"* ]]'

release "$digest"
echo 'echo changed' >> "$work/served"
out=$(run 'install_mockzilla; mockzilla') && code=0 || code=$?
check "another file is refused" '[ "$code" = 1 ] && [[ "$out" == *"::error::"*"sha256"* && "$out" != *"the CLI ran"* ]]'

out=$(run 'echo "first line"') || true
check "the token input is masked before anything prints" '[[ "$out" == *"::add-mask::github-token"*"first line" ]]'
check "the password is masked before anything prints" '[[ "$out" == *"::add-mask::50%25-off"*"first line" ]]'

out=$(run 'token=$(ingest_token); echo "got=$token"') || true
check "the run token is masked" '[[ "$out" == *"::add-mask::id-token-1"* ]]'
check "the mask is not part of the token" '[[ "$out" == *"got=id-token-1" ]]'

echo "functions_test: ok"
