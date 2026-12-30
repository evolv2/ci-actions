#!/usr/bin/env bash
# Pick the version to deliver, or decide that nothing goes. Writes `sha` and
# `version` to $GITHUB_OUTPUT; an empty `sha` means there is nothing to do. A
# refusal or a read that failed exits 1: it never looks like "nothing to do".
#
#   COMMIT empty  the version that runs on the test installation now
#   COMMIT set    that commit, also when dev has moved on since
#
# Either way the commit must be on dev and its newest publish on the test
# installation must have succeeded. Those facts come from the environments and
# from git, never from commit statuses: anyone with write access can set one.
#
# Never back by accident: a version that is not newer than what the customer
# runs, or for which that cannot be told, is refused unless TERUG=true.
#
# Env: APP_ID NS EVA_URL KLANT_KEY TEST_URL TEST_KEY GH_TOKEN SWITCH COMMIT
#      TERUG OPNIEUW EVENT REF DEFAULT_BRANCH ACTOR, and GitHub's own
#      GITHUB_API_URL GITHUB_REPOSITORY GITHUB_OUTPUT
set -euo pipefail

# Text from outside goes into a log line: one line, so it cannot start a
# workflow command of its own.
clean() { tr -d '\r\n' <<<"$1" | head -c 400; }
fail() { echo "::error::$(clean "$*"); nothing is published." >&2; exit 1; }
none() { echo "::notice::$(clean "$*")"; echo "sha=" >> "$GITHUB_OUTPUT"; exit 0; }

COMMIT="${COMMIT:-}"; TERUG="${TERUG:-false}"; OPNIEUW="${OPNIEUW:-false}"

[ "${EVENT:-}" = "workflow_dispatch" ] || fail "A delivery is started by hand, not by '${EVENT:-unknown}'"
for name in APP_ID NS EVA_URL TEST_URL GH_TOKEN; do
  [ -n "${!name:-}" ] || fail "${name} is empty"
done
if [ -z "${KLANT_KEY:-}" ] || [ -z "${TEST_KEY:-}" ]; then
  fail "The publish key of ${NS} or of the test installation is missing in this Environment"
fi
# Our own test installation may always be tried; a customer needs an open
# switch and the workflow of the default branch. Only the word `aan` is open.
if [ "$EVA_URL" != "$TEST_URL" ]; then
  [ "${SWITCH:-}" = "aan" ] || fail "KLANT_UITROL is '${SWITCH:-}', not 'aan': ${NS} is closed"
  if [ -z "${DEFAULT_BRANCH:-}" ] || [ "${REF:-}" != "refs/heads/${DEFAULT_BRANCH}" ]; then
    fail "Start this workflow from the default branch, not from '${REF:-unknown}'"
  fi
fi

# curl without -f: that hides the status, and the status says why it failed.
# Headers go in through a file descriptor, so no key is in a process list.
read_app() {  # <url> <key> <path> -> JSON
  local out code
  out=$(curl -sS --max-time 60 -w '\n%{http_code}' -H @<(printf 'X-API-Key: %s\n' "$2") \
    "$1/api/apps/${APP_ID}/$3") || fail "Reading $3 from $1 did not complete"
  code="${out##*$'\n'}"
  [ "$code" = "200" ] || fail "Reading $3 from $1 failed with HTTP ${code}: ${out%$'\n'*}"
  printf '%s' "${out%$'\n'*}"
}
read_list() {  # <url> <key> <publishes|versions> <limit> -> the array; no array is a failed read
  local body
  body=$(read_app "$1" "$2" "$3?limit=$4") || exit 1
  jq -ce --arg k "$3" '.[$k] | arrays' <<<"$body" || fail "$1 answered without a list of $3"
}
gh_api() {  # <path> -> JSON; anything but 2xx is an error
  local out code
  out=$(curl -sS --max-time 60 -w '\n%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$GH_TOKEN") \
    -H "Accept: application/vnd.github+json" "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/$1") || return 1
  code="${out##*$'\n'}"
  if [ "${code:0:1}" != "2" ]; then echo "::warning::GET $1 gave HTTP ${code}" >&2; return 1; fi
  printf '%s' "${out%$'\n'*}"
}
# <a> <b> -> where b stands from a: ahead, behind, identical or diverged
compare() { gh_api "compare/$1...$2" | jq -r '.status // empty'; }
SHA40='^[0-9a-f]{40}$'
full_sha() {  # <short or full sha> -> the full sha of exactly that commit
  local full
  full=$(gh_api "commits/$1" | jq -r '.sha // empty') || return 1
  # A branch or tag can carry a hex name: the answer must be that commit.
  [[ "$full" =~ $SHA40 ]] && [ "${full:0:${#1}}" = "$1" ] || return 1
  printf '%s' "$full"
}

# What the builds call a version on dev. With tags 1.10.0-48-g36702e1-dev,
# without tags 36702e1-dev, exactly on a tag 1.10.0-dev. The last one names no
# commit; the platform keeps the commit of every version it registered.
DEV_BUILD='^([0-9]+\.[0-9]+\.[0-9]+(-[0-9]+-g[0-9a-f]{7,40})?|[0-9a-f]{7,40})-dev$'
IN_NAME='^([0-9]+\.[0-9]+\.[0-9]+-[0-9]+-g)?([0-9a-f]{7,40})-dev$'
commit_of() {  # <version> -> its full sha, or 1 when that cannot be told
  local known
  if [[ "$1" =~ $IN_NAME ]]; then full_sha "${BASH_REMATCH[2]}"; return; fi
  known=$(jq -r --arg v "$1" '[.[] | select(.version == $v) | .commit_sha // empty][0] // empty' <<<"$versions")
  if [[ "$known" =~ $SHA40 ]]; then full_sha "$known"; return; fi
  # A release that dropped out of the platform's list: its tag, by full name.
  if [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    known=$(gh_api "commits/tags/v$1" | jq -r '.sha // empty') || return 1
    [[ "$known" =~ $SHA40 ]] || return 1
    printf '%s' "$known"; return
  fi
  return 1
}

versions=$(read_list "$TEST_URL" "$TEST_KEY" versions 100)

# 1. The version and its commit.
if [ -n "$COMMIT" ]; then
  [[ "$COMMIT" =~ ^[0-9a-f]{7,40}$ ]] || fail "'${COMMIT:0:60}' is not a commit (7 to 40 hex characters)"
  sha=$(full_sha "$COMMIT") || fail "${COMMIT} does not resolve to one commit"
else
  test_app=$(read_app "$TEST_URL" "$TEST_KEY" status)
  version=$(jq -r 'select(.installed == true) | .version // empty' <<<"$test_app")
  [ -n "$version" ] || fail "${APP_ID} does not run on the test installation, so there is no tested version"
  [[ "$version" =~ $DEV_BUILD ]] || fail "The test installation runs '${version}', which is not a build of dev"
  sha=$(commit_of "$version") || fail "The commit of ${version} could not be read"
fi

# 2. On dev? The head by its full ref: the bare name "dev" can also be a tag.
dev_head=$(gh_api "git/ref/heads/dev" | jq -r '.object.sha // empty') || fail "Could not read the head of dev"
[[ "$dev_head" =~ $SHA40 ]] || fail "Could not read the head of dev"
rel=$(compare "$sha" "$dev_head") || fail "Could not compare ${sha:0:7} with dev"
if [ "$rel" != "identical" ] && [ "$rel" != "ahead" ]; then
  fail "${sha:0:7} is not on dev (compare: ${rel:-unknown})"
fi

# 3. Did it pass on the test installation? The newest publish decides.
tested=$(read_list "$TEST_URL" "$TEST_KEY" publishes 100)
if [ -n "$COMMIT" ]; then
  version=$(jq -r --arg sha "$sha" --arg dev "$DEV_BUILD" --arg name "$IN_NAME" --argjson versions "$versions" '
    [.[] | .version // "" | select(test($dev)) | . as $v
      | (if test($name) then capture("(^|-g)(?<s>[0-9a-f]{7,40})-dev$").s
         else ([$versions[] | select(.version == $v) | .commit_sha // empty][0] // "") end) as $s
      | select(($s | length) >= 7 and ($sha | startswith($s)))][0] // empty' <<<"$tested")
  [ -n "$version" ] || fail "${sha:0:7} is not in the last 100 publishes on the test installation; choose a commit that ran there"
fi
state=$(jq -r --arg v "$version" '[.[] | select(.version == $v)][0].status // "unknown"' <<<"$tested")
[ "$state" = "succeeded" ] || fail "${version} did not pass on the test installation (${state})"

# 4. What does the customer run, and is this newer?
klant=$(read_app "$EVA_URL" "$KLANT_KEY" status)
[ "$(jq -r '.installed // false' <<<"$klant")" = "true" ] || fail "${APP_ID} is not installed at ${NS}"
now=$(jq -r '.version // empty' <<<"$klant")
[ "$now" != "$version" ] || none "${version} already runs at ${NS}."
why=""
if ! now_sha=$(commit_of "$now"); then
  why="${NS} runs '${now:-unknown}', of which the commit is not known, so it is unknown whether ${version} is newer"
elif ! rel=$(compare "$now_sha" "$sha"); then
  why="${version} could not be compared with ${now} at ${NS}, so it is unknown whether it is newer"
else
  case "$rel" in
    ahead|identical) ;;
    behind) why="${version} is older than ${now}, which runs at ${NS}" ;;
    *) why="${version} does not contain everything in ${now}, which runs at ${NS} (compare: ${rel:-unknown})" ;;
  esac
fi
if [ -n "$why" ]; then
  [ "$TERUG" = "true" ] || fail "${why}. Run again with 'terug' to go back on purpose"
  echo "::warning::$(clean "${why}. Delivered anyway: ${ACTOR:-someone} chose 'terug'.")"
fi

# 5. Failed there before? Trying again is a rollout and a rollback at a
# production customer, so that is chosen, with `opnieuw`.
history=$(read_list "$EVA_URL" "$KLANT_KEY" publishes 50)
failed=$(jq -r --arg v "$version" \
  '[.[] | select(.version == $v and (.status == "failed" or .status == "rolled_back" or .status == "rollback_failed"))] | length' <<<"$history")
if [ "$failed" != "0" ] && [ "$OPNIEUW" != "true" ]; then
  fail "${version} failed at ${NS} before. Run again with 'opnieuw' to try it once more"
fi

echo "sha=${sha}" >> "$GITHUB_OUTPUT"
echo "version=${version}" >> "$GITHUB_OUTPUT"
echo "::notice::${version} (${sha:0:7}) goes to ${NS}."
