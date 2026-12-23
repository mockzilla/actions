#!/usr/bin/env bash
# Shared helpers sourced by portable and codegen actions.
# Expects these env vars to be set by the caller:
#   GITHUB_TOKEN, REPO, EVENT, ACTION, REF, DEFAULT_BRANCH, PR_NUMBER,
#   PR_FROM_FORK, PREFERRED_REGION, ENVIRONMENT, HOST, TIMEOUT_MINUTES

# A pull request deploys as pr-<number>: the ref is one URL segment, and a branch name can hold slashes.
# A push to the default branch blanks the ref; any other push keeps its branch name so it can't clobber the default slot.
if [ "$EVENT" = "pull_request" ]; then
  REF="pr-${PR_NUMBER}"
elif [ "$REF" = "$DEFAULT_BRANCH" ]; then
  REF=""
fi

NO_TOKEN_MSG="Mockzilla could not get this run's token from GitHub"

# require_id_token stops a run that cannot get a token GitHub signs for it: a
# pull request from a fork, or a workflow without the id-token: write permission.
require_id_token() {
  if [ "$PR_FROM_FORK" = "true" ]; then
    echo "::notice::Mockzilla does not deploy pull requests from forks"
    exit 0
  fi
  if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]; then
    post_error "Mockzilla needs the id-token: write permission. Add it under permissions: in this workflow."
    exit 1
  fi
}

# ingest_token prints a token GitHub signs for this run, naming its repository,
# ref and event. It lives a few minutes, so every request takes a fresh one.
ingest_token() {
  local token
  token=$(curl -sf -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=https%3A%2F%2Fingest.mockzilla.org" | jq -r '.value // empty')
  [ -n "$token" ] || return 1
  mask "$token" >&2
  echo "$token"
}

# install_mockzilla downloads the latest release's CLI and puts it on PATH once
# its sha256 is the one GitHub lists for that file.
install_mockzilla() {
  local dir release tag asset want got
  dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/mockzilla.XXXXXX")
  release=$(GH_TOKEN="${GH_TOKEN:-$GITHUB_TOKEN}" gh api repos/mockzilla/mockzilla/releases/latest \
    --jq '.tag_name as $tag | .assets[] | select(.name | endswith("-linux-amd64")) | "\($tag) \(.name) \(.digest)"')
  read -r tag asset want <<< "$release"
  GH_TOKEN="${GH_TOKEN:-$GITHUB_TOKEN}" gh release download "$tag" \
    --repo mockzilla/mockzilla \
    --pattern "$asset" \
    --output "$dir/mockzilla"
  got=$({ sha256sum "$dir/mockzilla" 2>/dev/null || shasum -a 256 "$dir/mockzilla"; } | cut -d' ' -f1)
  if [ "sha256:$got" != "$want" ]; then
    rm -f "$dir/mockzilla"
    post_error "The mockzilla CLI was not installed: its sha256 does not match the release"
    exit 1
  fi
  chmod +x "$dir/mockzilla"
  export PATH="$dir:$PATH"
}

# command_text escapes text for a workflow command, so a newline in it cannot start another command.
command_text() {
  local s="$1"
  s="${s//%/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

# mask hides a value in the log from here on.
mask() {
  [ -z "$1" ] || echo "::add-mask::$(command_text "$1")"
}

mask "$GITHUB_TOKEN"
mask "$BASIC_AUTH_PASSWORD"

# uri prints its argument encoded for a URL query.
uri() {
  jq -rn --arg v "$1" '$v | @uri'
}

post_error() {
  local msg="$1" upgrade="$2"
  local comment="**Mockzilla:** $msg"
  [ -n "$upgrade" ] && comment="$comment - [upgrade]($upgrade)"
  echo "::error::$(command_text "$msg")"
  if [ -n "$PR_NUMBER" ]; then
    gh pr comment "$PR_NUMBER" --body "$comment" --edit-last 2>/dev/null || \
    gh pr comment "$PR_NUMBER" --body "$comment"
  fi
}

# A deployment reports active once it is provisioned, which is not the same as
# ready to answer: the first request through builds the route registry, and on
# a large spec that can outrun the gateway and come back as a 504. Spend one
# request here so the caller's first one is not the one that pays for it.
# Never fails the build; a simulation that is slow to warm is still a success.
warm_up() {
  local url="$1"
  curl -s -o /dev/null --max-time 30 --retry 3 --retry-delay 5 --retry-all-errors "$url" || true
}

post_success() {
  local url="$1"
  local terms_notice=""
  if [ "$FIRST_USE" = "true" ]; then
    terms_notice=$'\n\nBy using Mockzilla you agree to our [Terms of Service](https://mockzilla.org/terms/) and [Privacy Policy](https://mockzilla.org/privacy/).'
  fi
  echo "::notice::Mockzilla simulation live at $(command_text "$url")"
  echo "url=${url//[$'\r\n']/}" >> "$GITHUB_OUTPUT"
  {
    echo "### Mockzilla"
    echo "Simulation live at $url"
    [ -n "$terms_notice" ] && echo "$terms_notice"
  } >> "$GITHUB_STEP_SUMMARY"
  if [ -n "$PR_NUMBER" ]; then
    gh pr comment "$PR_NUMBER" --body "**Mockzilla:** simulation live at $url${terms_notice}" --edit-last 2>/dev/null || \
    gh pr comment "$PR_NUMBER" --body "**Mockzilla:** simulation live at $url${terms_notice}"
  fi
}

# surface_warnings <response-json>
# Emits non-fatal notices from an ingest response as GitHub warnings (and a PR
# comment) without failing the build.
surface_warnings() {
  local resp="$1" warning
  while IFS= read -r warning; do
    [ -z "$warning" ] && continue
    echo "::warning::Mockzilla: $(command_text "$warning")"
    if [ -n "$PR_NUMBER" ]; then
      gh pr comment "$PR_NUMBER" --body "**Mockzilla:** $warning" 2>/dev/null || true
    fi
  done < <(echo "$resp" | jq -r '.warnings[]? // empty' 2>/dev/null)
}

# handle_teardown <mode>
# Sends teardown request and exits 0.
handle_teardown() {
  local mode="$1" token
  token=$(ingest_token) || { post_error "$NO_TOKEN_MSG"; exit 0; }
  curl -sf -X POST "https://ingest.mockzilla.org/webhook?ref=$(uri "$REF")" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "$(jq -cn --arg repo "$REPO" --arg event "$EVENT" --arg action "$ACTION" --arg mode "$mode" \
      '{repo: $repo, event: $event, action: $action, mode: $mode}')" \
    2>&1 || post_error "Mockzilla teardown failed"
  exit 0
}

# handle_delete <mode>
# Sends a sim-level delete request and exits 0.
# Releases the org's sim slot by removing the entire simulation for this repo.
handle_delete() {
  local mode="$1"
  local http_code token
  token=$(ingest_token) || { post_error "$NO_TOKEN_MSG"; exit 1; }
  http_code=$(curl -s -o /tmp/mz-response.json -w "%{http_code}" \
    -X DELETE "https://ingest.mockzilla.org/webhook" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "$(jq -cn --arg repo "$REPO" --arg mode "$mode" '{repo: $repo, mode: $mode}')")
  if [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ] 2>/dev/null; then
    local err_message
    err_message=$(jq -r '.message // empty' /tmp/mz-response.json 2>/dev/null)
    [ -z "$err_message" ] && err_message="Mockzilla delete failed (HTTP ${http_code})"
    post_error "$err_message"
    exit 1
  fi
  echo "::notice::Mockzilla: repository removed"
  exit 0
}

# require_basic_auth_pair
# Exits 1 when exactly one of the basic auth username and password is set.
require_basic_auth_pair() {
  if [ -n "$BASIC_AUTH_USER" ] && [ -z "$BASIC_AUTH_PASSWORD" ]; then
    post_error "basic-auth-user is set but basic-auth-password is empty. Set basic-auth-password, and if it comes from a secret, note that Dependabot runs get no Actions secrets."
    exit 1
  fi
  if [ -z "$BASIC_AUTH_USER" ] && [ -n "$BASIC_AUTH_PASSWORD" ]; then
    post_error "basic-auth-password is set but basic-auth-user is empty. Set basic-auth-user too."
    exit 1
  fi
}

# register_upload <mode>
# POSTs to ingest, validates response, sets UPLOAD_URL.
# Exits 1 on any error.
register_upload() {
  local mode="$1" body
  body=$(jq -cn \
    --arg repo "$REPO" --arg event "$EVENT" --arg action "$ACTION" --arg mode "$mode" \
    --arg region "$PREFERRED_REGION" --arg host "$HOST" \
    --arg ba_user "$BASIC_AUTH_USER" --arg ba_pass "$BASIC_AUTH_PASSWORD" \
    --arg environment "$ENVIRONMENT" --arg ips "$ALLOWED_IPS" --arg services "$SERVICES_JSON" '
    {repo: $repo, event: $event, action: $action, mode: $mode}
    + (if $region != "" then {preferred_region: $region} else {} end)
    + (if $environment != "" then {environment: ($environment | fromjson)} else {} end)
    + (if $host != "" then {host: $host} else {} end)
    + (if $ba_user != "" then {basic_auth_user: $ba_user} else {} end)
    + (if $ba_pass != "" then {basic_auth_password: $ba_pass} else {} end)
    + (if $ips != "" then {allowed_ips: ($ips | fromjson)} else {} end)
    + (if $services != "" and $services != "[]" then {services: ($services | fromjson)} else {} end)
  ') || {
    post_error "The environment or allowed-ips input is not valid JSON"
    exit 1
  }

  local http_code response token
  token=$(ingest_token) || { post_error "$NO_TOKEN_MSG"; exit 1; }
  http_code=$(curl -s -w "%{http_code}" \
    -o /tmp/mz-response.json \
    -X POST "https://ingest.mockzilla.org/webhook?ref=$(uri "$REF")" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "$body")
  response=$(cat /tmp/mz-response.json 2>/dev/null)
  echo "::debug::Ingest HTTP ${http_code}"

  if [ "$http_code" -lt 200 ] || [ "$http_code" -ge 300 ] 2>/dev/null; then
    local err_message
    err_message=$(echo "$response" | jq -r '.message // empty' 2>/dev/null)
    if [ -n "$err_message" ]; then
      post_error "$err_message"
    else
      post_error "Mockzilla publish failed (HTTP ${http_code})"
    fi
    exit 1
  fi

  local error message upgrade_url
  error=$(echo "$response" | jq -r '.error // empty')
  message=$(echo "$response" | jq -r '.message // empty')
  upgrade_url=$(echo "$response" | jq -r '.upgrade_url // empty')

  if [ -n "$error" ]; then
    post_error "$message" "$upgrade_url"
    exit 1
  fi

  UPLOAD_URL=$(echo "$response" | jq -r '.upload_url // empty')
  mask "$UPLOAD_URL"
  if [ -z "$UPLOAD_URL" ]; then
    post_error "No upload URL returned from Mockzilla"
    exit 1
  fi

  DEPLOYMENT_ID=$(echo "$response" | jq -r '.deployment_id // empty')
  UPLOAD_HEADERS=$(echo "$response" | jq -c '.upload_headers // {}')
  if [ -z "$DEPLOYMENT_ID" ]; then
    post_error "No deployment ID returned from Mockzilla"
    exit 1
  fi

  FIRST_USE=$(echo "$response" | jq -r '.first_use // empty')

  surface_warnings "$response"
}

# upload_artifact <file> <content type> <error message>
# PUTs the artifact to UPLOAD_URL with the headers ingest asked for.
upload_artifact() {
  local file="$1" content_type="$2" fail_message="$3" header
  local -a headers=(-H "Content-Type: $content_type")
  while IFS= read -r header; do
    [ -n "$header" ] && headers+=(-H "$header")
  done < <(echo "$UPLOAD_HEADERS" | jq -r 'to_entries[] | "\(.key): \(.value)"')
  curl -sf -X PUT "$UPLOAD_URL" "${headers[@]}" --data-binary @"$file" || {
    post_error "$fail_message"
    exit 1
  }
}

poll_status() {
  local org repo deadline resp status elapsed err live_url token http_code
  org=$(echo "$REPO" | cut -d/ -f1)
  repo=$(echo "$REPO" | cut -d/ -f2)
  deadline=$(( $(date +%s) + TIMEOUT_MINUTES * 60 ))
  sleep 15
  while true; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      post_error "Mockzilla simulation did not become active within ${TIMEOUT_MINUTES} minutes"
      exit 1
    fi
    token=$(ingest_token) || { post_error "$NO_TOKEN_MSG"; exit 1; }
    http_code=$(curl -s -o /tmp/mz-status.json -w "%{http_code}" \
      "https://ingest.mockzilla.org/webhook?org=$(uri "$org")&repo=$(uri "$repo")&deployment=$(uri "$DEPLOYMENT_ID")" \
      -H "Authorization: Bearer $token" 2>/dev/null)
    resp=$(cat /tmp/mz-status.json 2>/dev/null)
    if [ "$http_code" = "404" ]; then
      post_error "Mockzilla has no record of this deploy"
      exit 1
    fi
    if [ -z "$resp" ]; then
      echo "Waiting for Mockzilla simulation... (no response yet)"
      sleep 15
      continue
    fi
    status=$(echo "$resp" | jq -r '.status // empty' 2>/dev/null)
    if [ -z "$status" ]; then
      echo "Waiting for Mockzilla simulation..."
    else
      elapsed=$(echo "$resp" | jq -r '.elapsed_ms // 0' 2>/dev/null)
      echo "Waiting for Mockzilla simulation... status=$(command_text "$status") elapsed=$(command_text "$elapsed")ms"
    fi
    case "$status" in
      active)
        live_url=$(echo "$resp" | jq -r '.url // empty')
        warm_up "$live_url"
        post_success "$live_url"
        exit 0
        ;;
      failed)
        err=$(echo "$resp" | jq -r '.error // "unknown error"')
        post_error "Mockzilla simulation failed: $err"
        exit 1
        ;;
      cancelled)
        echo "::notice::Mockzilla: a newer push replaced this deploy"
        exit 0
        ;;
    esac
    sleep 15
  done
}
