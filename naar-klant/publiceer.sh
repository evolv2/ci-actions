#!/usr/bin/env bash
# Publish one version of an app to one EVA environment and wait for the
# outcome. The platform registers the version, rolls out the exact tag,
# verifies before and after, and rolls back by itself on a regression.
#
# Runs in a checkout of the delivered commit and only READS files there: the
# manifest, the prompts it names and the changelog. No script of that commit
# runs, because this step holds the customer's key.
#
# Env: EVA_URL PUBLISH_KEY APP_ID VERSION COMMIT_SHA; POLL_SECONDS (tests)
set -euo pipefail

clean() { tr -d '\r\n' <<<"$1" | head -c 800; }
fail() { echo "::error::$(clean "$*")" >&2; exit 1; }
warnings() { jq -r '.warnings[]? | tostring | gsub("[\r\n]"; " ") | "::warning::" + .' <<<"$1"; }

[ -n "${PUBLISH_KEY:-}" ] || fail "No publish key for ${EVA_URL}"
root=$(pwd -P)
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/naar-klant.XXXXXX")
trap 'rm -rf -- "${work:?}"' EXIT
manifest="$work/manifest.json"

inside() {  # <relative path> -> its real path, only for a file inside this checkout
  local real
  case "$1" in /*|*..*|*\\*) return 1 ;; esac
  real=$(realpath -e -- "$root/$1" 2>/dev/null) || return 1
  [[ "$real" = "$root"/* ]] && [ -f "$real" ] || return 1
  printf '%s' "$real"
}

# The platform never reads files and refuses a manifest with only the paths of
# its prompts, so their text goes in here. Without "$schema": that is for an
# editor, and its "../" reads as path traversal to the firewall (403).
source=$(inside eva-app.manifest.json) || fail "eva-app.manifest.json is missing in ${COMMIT_SHA:0:7}"
jq 'del(."$schema")' "$source" > "$manifest"
inline() {  # <list> <path field> <text field>
  local i rel file n
  n=$(jq --arg l "$1" '(.[$l] // []) | length' "$manifest")
  for ((i = 0; i < n; i++)); do
    rel=$(jq -r --arg l "$1" --argjson i "$i" --arg f "$2" '.[$l][$i][$f] // empty' "$manifest")
    [ -n "$rel" ] || continue
    file=$(inside "$rel") || fail "$1 $i: $2 '${rel}' is not a file inside the repository"
    jq --arg l "$1" --argjson i "$i" --arg t "$3" --rawfile text "$file" '.[$l][$i][$t] = $text' \
      "$manifest" > "$manifest.new"
    mv "$manifest.new" "$manifest"
  done
}
inline agents system_prompt_file system_prompt
inline triggers task_template_file task_template

# What people read under "Wat is nieuw": the app's own list, else the git log.
if news=$(inside src/lib/wijzigingen.json); then
  jq -r '.[0] | "v\(.versie) — \(.titel)\n" + (.punten | map("- " + .) | join("\n"))' "$news" > "$work/changelog"
else
  git log --oneline -10 > "$work/changelog"
fi

# The body goes in as a file: with the prompts in it, it is larger than one
# argument may be (128 KiB), and curl would not even start.
jq -n --arg version "$VERSION" --arg sha "$COMMIT_SHA" \
  --rawfile changelog "$work/changelog" --slurpfile manifest "$manifest" \
  '{version: $version, image_tag: $version, changelog: $changelog[0:20000], commit_sha: $sha, rollout: true,
    wait: false, rollout_timeout: 300, manifest: $manifest[0]}' > "$work/body.json"

call() {  # <max seconds> <curl arguments> -> sets `code` and `body`
  local out
  out=$(curl -sS --max-time "$1" -w '\n%{http_code}' -H @<(printf 'X-API-Key: %s\n' "$PUBLISH_KEY") "${@:2}") || return 1
  code="${out##*$'\n'}"; body="${out%$'\n'*}"
}

call 300 -X POST -H "Content-Type: application/json" --data-binary "@$work/body.json" \
  "${EVA_URL}/api/apps/${APP_ID}/publish" || fail "The publish request to ${EVA_URL} did not complete; look there before trying again"
[ "${code:0:1}" = "2" ] || fail "Publish to ${EVA_URL} failed with HTTP ${code}: ${body}"
warnings "$body"

if [ "$code" != "202" ]; then
  [ "$(jq -r '.rolled_out // false' <<<"$body")" = "true" ] || fail "${VERSION} is registered but not rolled out: ${body}"
  echo "::notice::${APP_ID} ${VERSION} runs at ${EVA_URL}."
  exit 0
fi

# 202: the rollout runs in the background. Holding one request open does not
# work: the load balancer cuts an idle connection after 50 seconds.
status_url=$(jq -r '.status_url // empty' <<<"$body")
[[ "$status_url" =~ ^/api/[A-Za-z0-9_/.-]+$ ]] || fail "The publish was accepted without a usable status_url: ${body}"
# The platform's scan and signature (up to 15 minutes), the rollout and verify.
deadline=$((SECONDS + 1260))
while :; do
  sleep "${POLL_SECONDS:-10}"
  if ! call 30 "${EVA_URL}${status_url}"; then
    echo "::warning::The status request did not complete; trying again."
  elif [ "${code:0:1}" = "5" ]; then
    echo "::warning::The status answered HTTP ${code}; trying again."
  elif [ "$code" != "200" ]; then
    fail "Reading the status failed with HTTP ${code}: ${body}"
  else
    state=$(jq -r '.status // "unknown"' <<<"$body")
    detail=$(clean "$(jq -r '.detail // ""' <<<"$body")")
    echo "status $(clean "$state"): ${detail}"
    case "$state" in
      succeeded)
        warnings "$body"
        echo "::notice::${APP_ID} ${VERSION} runs at ${EVA_URL}."
        exit 0 ;;
      failed|rolled_back|rollback_failed) fail "Rollout ${state}: ${detail}" ;;
    esac
  fi
  [ "$SECONDS" -lt "$deadline" ] || fail "Not done after 21 minutes; look at ${EVA_URL}${status_url}"
done
