#!/usr/bin/env bash
# Tests for circleci/npm-publish, with the real npm client against a local fake of npmjs and
# Artifactory. Needs bash, node, npm, jq and curl. No network access or real credentials.
#
# The fake runs on the first node on PATH. To test the script with another npm, put that node's
# bin folder in SCRIPT_PATH, e.g. SCRIPT_PATH=~/.nvm/versions/node/v18.20.8/bin for npm 10.
#
# Usage: test/npm-publish/npm-publish-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../../circleci/npm-publish"

TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/npm-publish-test.XXXXXXXX")"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; fi || true
  case "${TEST_DIR:-}" in
    */npm-publish-test.????????) [[ -d "$TEST_DIR" ]] && rm -rf -- "${TEST_DIR:?}" ;;
  esac
}
trap cleanup EXIT

node "$HERE/fake_registries.mjs" "$TEST_DIR/port" &
SERVER_PID=$!
for _ in $(seq 50); do [[ -s "$TEST_DIR/port" ]] && break; sleep 0.1; done
[[ -s "$TEST_DIR/port" ]] || { echo "fake registries didn't start" >&2; exit 1; }
BASE="http://127.0.0.1:$(cat "$TEST_DIR/port")"

SCRIPT_PATH="${SCRIPT_PATH:-}"
echo "npm $(PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" npm -v)"

# A clean home, so ~/.npmrc is the script's own and can be checked.
export HOME="$TEST_DIR/home"
mkdir -p "$HOME"
export npm_config_cache="$TEST_DIR/npm-cache"
# npm still retries a 500 on publish, but after 0.1s rather than its default 10s and 60s.
export npm_config_fetch_retry_mintimeout=100 npm_config_fetch_retry_maxtimeout=200
# The registry re-read after a publish waits 0-1s between attempts instead of 2s and more.
export INTEGRITY_RETRY_SECONDS=0
export NPMJS_REGISTRY="$BASE/npmjs/"
export ARTIFACTORY_URL="$BASE/art"
unset CIRCLE_OIDC_TOKEN_V2
NPM_TOKEN="npmjs-test-token"

PASSED=0 FAILED=0
OUT="$TEST_DIR/out"

EMPTY='{}'
scenario() { curl -fsS -X POST --data-binary "${1:-$EMPTY}" "$BASE/_admin/load" >/dev/null; }
state() { curl -fsS "$BASE/_admin/state" | jq -r "$1"; }
# load_state JQ: replace the fake's packages with JQ applied to its current state.
load_state() { curl -fsS -X POST --data-binary "$(curl -fsS "$BASE/_admin/state" | jq "$1")" "$BASE/_admin/load" >/dev/null; }

# run DIR: run the script on DIR as CI does, with $NPM_TOKEN as the first argument unless it's
# empty. Each run starts without ~/.npmrc, as a CI job does.
run() {
  STATUS=0
  rm -f "$HOME/.npmrc"
  if [[ -n "$NPM_TOKEN" ]]; then
    (cd "$TEST_DIR" && PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" bash "$SCRIPT" "$NPM_TOKEN" "$1") >"$OUT" 2>&1 || STATUS=$?
  else
    (cd "$TEST_DIR" && PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" bash "$SCRIPT" "$1") >"$OUT" 2>&1 || STATUS=$?
  fi
}

check() {
  local description="$1" actual="$2" expected="$3"
  if [[ "$actual" == "$expected" ]]; then
    PASSED=$((PASSED + 1))
  else
    FAILED=$((FAILED + 1))
    printf 'FAIL %s\n  expected: %s\n  actual:   %s\n  output:\n' "$description" "$expected" "$actual"
    sed 's/^/    /' "$OUT"
  fi
}

# module DIR NAME VERSION [EXTRA_JSON]: write a minimal package.
module() {
  mkdir -p "$1"
  jq -n --arg name "$2" --arg version "$3" --argjson extra "${4:-$EMPTY}" \
    '{name: $name, version: $version, files: ["index.js", "built.txt"]} + $extra' >"$1/package.json"
  echo "module.exports = 1;" >"$1/index.js"
}

echo "an @clever package goes to npmjs and the registry, with the same integrity"
scenario
module "$TEST_DIR/a" "@clever/a" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run a
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs["@clever/a"].versions | has("1.0.0")')" true
check "in the registry" "$(state '.registries.art["@clever/a"].versions | has("1.0.0")')" true
check "same integrity" "$(state '.registries.npmjs["@clever/a"].versions["1.0.0"].integrity == .registries.art["@clever/a"].versions["1.0.0"].integrity')" true
check "integrity checked" "$(grep -c 'matches the packed tarball' "$OUT")" 1
check "latest tag in the registry" "$(state '.registries.art["@clever/a"].tags.latest')" "1.0.0"
check "no token in output" "$(grep -cE 'npmjs-test-token|art-test-token|publisher-oidc' "$OUT" || true)" 0
check "~/.npmrc has the npmjs token only" "$(grep -c '_authToken=npmjs-test-token' "$HOME/.npmrc"),$(grep -c 'art-test-token' "$HOME/.npmrc" || true)" "1,0"
check "no tarball left in the package" "$(ls "$TEST_DIR"/a/*.tgz 2>/dev/null | wc -l | tr -d ' ')" 0
check "no unauthenticated requests" "$(state .bad_auth)" 0

echo "a re-run skips both, after checking the registry's copy matches npmjs's"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run a
check "exit status" "$STATUS" 0
check "nothing published" "$(state '.publishes | [.npmjs, .art] | join(",")')" "1,1"
check "says the registry has it" "$(grep -c 'Skipped the registry, @clever/a@1.0.0 already published there' "$OUT")" 1

echo "an existing ~/.npmrc fails, as before"
echo "registry=https://example.invalid/" >"$HOME/.npmrc"
STATUS=0
(cd "$TEST_DIR" && PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" bash "$SCRIPT" "$NPM_TOKEN" a) >"$OUT" 2>&1 || STATUS=$?
check "exit status" "$STATUS" 1
check "says so" "$(grep -c 'already exists, but publish script expects it to not yet exist' "$OUT")" 1
check "~/.npmrc left alone" "$(cat "$HOME/.npmrc")" "registry=https://example.invalid/"

echo "a missing package folder fails"
run missing
check "exit status" "$STATUS" 1

echo "a version only npmjs has is copied to the registry byte for byte, without a rebuild"
scenario
module "$TEST_DIR/copy" "@clever/copy" "1.0.0" \
  "{\"scripts\": {\"prepublishOnly\": \"echo ran >> '$TEST_DIR/copy-builds'\"}}"
CIRCLE_OIDC_TOKEN_V2=unlisted-oidc run copy
check "first run: on npmjs only" "$(state '[(.registries.npmjs | has("@clever/copy")), (.registries.art | has("@clever/copy"))] | map(tostring) | join(",")')" "true,false"
echo "rebuilt" >"$TEST_DIR/copy/index.js"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run copy
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/copy"].versions | has("1.0.0")')" true
check "same integrity as npmjs" "$(state '.registries.npmjs["@clever/copy"].versions["1.0.0"].integrity == .registries.art["@clever/copy"].versions["1.0.0"].integrity')" true
check "not rebuilt" "$(wc -l <"$TEST_DIR/copy-builds" | tr -d ' ')" 1
check "npmjs not published again" "$(state .publishes.npmjs)" 1
check "says it copied" "$(grep -c 'Copying @clever/copy@1.0.0 from npmjs to the registry' "$OUT")" 1

echo "a registry copy that doesn't match npmjs's fails the job"
load_state '{npmjs: .registries.npmjs, art: (.registries.art | .["@clever/copy"].versions["1.0.0"].integrity = "sha512-different")}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run copy
check "exit status" "$STATUS" 1
check "says which" "$(grep -c "registry's copy of @clever/copy@1.0.0 doesn't match npmjs's" "$OUT")" 1

echo "a version only npmjs has, that can't be downloaded from npmjs, fails the job"
load_state '{npmjs: (.registries.npmjs | .["@clever/copy"].versions["1.0.0"] |= del(.data)), art: {}}'
# An empty npm cache, so npm has to ask npmjs: the earlier tests cached this tarball, and npm (10 at
# least) serves a cached tarball by its integrity hash without a request.
npm_config_cache="$TEST_DIR/npm-cache-empty" CIRCLE_OIDC_TOKEN_V2=publisher-oidc run copy
check "exit status" "$STATUS" 1
check "says so" "$(grep -c "Couldn't download @clever/copy@1.0.0 from npmjs" "$OUT")" 1

echo "a public package outside @clever goes to npmjs only"
scenario
module "$TEST_DIR/kayvee" "kayvee" "2.0.0"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run kayvee
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs.kayvee.versions | has("2.0.0")')" true
check "not in the registry" "$(state '.registries.art | has("kayvee")')" false
check "no credential requested" "$(state .exchanges)" 0

echo "a package under another scope goes to npmjs only, as before this change"
scenario
module "$TEST_DIR/other" "@clevereng/other" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run other
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs["@clevereng/other"].versions | has("1.0.0")')" true
check "not in the registry" "$(state '.registries.art | has("@clevereng/other")')" false

echo "a project with no credential publishes to npmjs, warns, and passes"
scenario
module "$TEST_DIR/b" "@clever/b" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=unlisted-oidc CIRCLE_PROJECT_ID=proj-123 run b
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs["@clever/b"].versions | has("1.0.0")')" true
check "not in the registry" "$(state '.registries.art | has("@clever/b")')" false
check "warning names the allowlist and project" "$(grep -c 'add CircleCI project proj-123' "$OUT")" 1
check "warning has Artifactory's reason" "$(grep -c 'no identity mapping matches' "$OUT")" 1

echo "a Reader credential (wrong branch) skips the registry with a warning"
scenario
CIRCLE_OIDC_TOKEN_V2=reader-oidc CIRCLE_BRANCH=feature run b
check "exit status" "$STATUS" 0
check "not in the registry" "$(state '.registries.art | has("@clever/b")')" false
check "warning names the branch" "$(grep -c 'install-only credential on feature' "$OUT")" 1

echo "without an OIDC token, the registry is skipped with a warning"
scenario
run b
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs["@clever/b"].versions | has("1.0.0")')" true
check "warning" "$(grep -c 'no CircleCI OIDC token' "$OUT")" 1

echo "a credential with no scope in the response is used"
scenario
CIRCLE_OIDC_TOKEN_V2=noscope-oidc run b
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/b"].versions | has("1.0.0")')" true

echo "a registry publish that fails after a credential was issued fails the job"
scenario '{"fail_art_publish": 99}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run b
check "exit status" "$(( STATUS != 0 ))" 1
check "npmjs still published first" "$(state '.registries.npmjs["@clever/b"].versions | has("1.0.0")')" true

echo "registry metadata that lags behind the publish is read again, and the job passes"
scenario '{"stale_art_reads": 2}'
module "$TEST_DIR/stale" "@clever/stale" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run stale
check "exit status" "$STATUS" 0
check "retried twice" "$(grep -c "The registry doesn't show @clever/stale@1.0.0 yet" "$OUT")" 2
check "integrity checked" "$(grep -c 'matches the packed tarball' "$OUT")" 1

echo "registry metadata that never shows the version fails the job after five reads"
scenario '{"stale_art_reads": 99}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run stale
check "exit status" "$STATUS" 1
check "retried four times" "$(grep -c "The registry doesn't show @clever/stale@1.0.0 yet" "$OUT")" 4
check "says it's missing" "$(grep -c 'registry missing' "$OUT")" 1

echo "copies that don't match fail the job"
scenario '{"corrupt_art": true}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run b
check "exit status" "$STATUS" 1
check "says which" "$(grep -c "registry's copy of @clever/b@1.0.0 doesn't match" "$OUT")" 1

echo "publishConfig.registry pointing at npmjs doesn't redirect the registry publish"
scenario
module "$TEST_DIR/c" "@clever/c" "1.0.0" "{\"publishConfig\": {\"registry\": \"$BASE/npmjs/\"}}"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run c
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/c"].versions | has("1.0.0")')" true

echo "a project .npmrc pointing @clever elsewhere doesn't redirect either publish"
scenario
module "$TEST_DIR/rc" "@clever/rc" "1.0.0"
echo "@clever:registry=https://example.invalid/" >"$TEST_DIR/rc/.npmrc"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run rc
check "exit status" "$STATUS" 0
check "in both" "$(state '[.registries.npmjs, .registries.art] | map(has("@clever/rc")) | all')" true

echo "prepublishOnly still runs, once, and its output is in the tarball"
scenario
module "$TEST_DIR/d" "@clever/d" "1.0.0" \
  "{\"scripts\": {\"prepublishOnly\": \"echo built > built.txt && echo ran >> '$TEST_DIR/prepublish-runs'\"}}"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run d
check "exit status" "$STATUS" 0
check "ran once" "$(wc -l <"$TEST_DIR/prepublish-runs" | tr -d ' ')" 1
mkdir -p "$TEST_DIR/unpack"
(cd "$TEST_DIR/unpack" && npm pack "@clever/d@1.0.0" --registry "$BASE/art/artifactory/api/npm/npm-hosted/" \
  --userconfig /dev/null "--//127.0.0.1:${BASE##*:}/art/artifactory/api/npm/npm-hosted/:_authToken=art-test-token" >/dev/null 2>&1)
check "built file in the registry's tarball" "$(tar -tzf "$TEST_DIR"/unpack/clever-d-1.0.0.tgz | grep -c 'package/built.txt')" 1

echo "a noisy prepare script doesn't break packing"
scenario
module "$TEST_DIR/noisy" "@clever/noisy" "1.0.0" '{"scripts": {"prepare": "echo building; echo {not json"}}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run noisy
check "exit status" "$STATUS" 0
check "in both" "$(state '[.registries.npmjs, .registries.art] | map(has("@clever/noisy")) | all')" true

echo "a stale tarball left in the package folder isn't published"
scenario
module "$TEST_DIR/old" "@clever/old" "1.0.0"
echo "stale" >"$TEST_DIR/old/clever-old-1.0.0.tgz"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run old
check "exit status" "$STATUS" 0
check "in both" "$(state '[.registries.npmjs, .registries.art] | map(has("@clever/old")) | all')" true

echo "publish and postpublish each run once, as with npm publish <folder>"
scenario
module "$TEST_DIR/h" "@clever/h" "1.0.0" \
  "{\"scripts\": {\"publish\": \"echo publish >> '$TEST_DIR/h-runs'\", \"postpublish\": \"echo postpublish >> '$TEST_DIR/h-runs'\"}}"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run h
check "exit status" "$STATUS" 0
check "each once, in order" "$(tr '\n' ',' <"$TEST_DIR/h-runs")" "publish,postpublish,"

echo "with npmjs down, an @clever package still goes to the registry, with a warning, and passes"
scenario '{"npmjs_down": true}'
module "$TEST_DIR/e" "@clever/e" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run e
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/e"].versions | has("1.0.0")')" true
check "warns about npmjs" "$(grep -c 'WARNING: publishing @clever/e@1.0.0 to npmjs failed' "$OUT")" 1
check "says how to fix" "$(grep -c "Re-run this job to publish the registry's copy" "$OUT")" 1

echo "a failed npmjs publish still publishes to the registry, and passes"
scenario '{"fail_npmjs_publish": 99}'
module "$TEST_DIR/f" "@clever/f" "1.0.0" \
  "{\"scripts\": {\"postpublish\": \"echo ran >> '$TEST_DIR/f-postpublish'\"}}"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run f
check "exit status" "$STATUS" 0
check "not on npmjs" "$(state '.registries.npmjs | has("@clever/f")')" false
check "in the registry" "$(state '.registries.art["@clever/f"].versions | has("1.0.0")')" true
check "postpublish ran once" "$(wc -l <"$TEST_DIR/f-postpublish" | tr -d ' ')" 1

echo "the re-run publishes the registry's copy to npmjs, without rebuilding or re-running scripts"
load_state '{npmjs: .registries.npmjs, art: .registries.art}'
echo "rebuilt" >"$TEST_DIR/f/index.js"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run f
check "exit status" "$STATUS" 0
check "on npmjs" "$(state '.registries.npmjs["@clever/f"].versions | has("1.0.0")')" true
check "same integrity as the registry" "$(state '.registries.npmjs["@clever/f"].versions["1.0.0"].integrity == .registries.art["@clever/f"].versions["1.0.0"].integrity')" true
check "says it used the registry's copy" "$(grep -c "npmjs gets the registry's copy" "$OUT")" 1
check "postpublish not run again" "$(wc -l <"$TEST_DIR/f-postpublish" | tr -d ' ')" 1
check "registry not published again" "$(state .publishes.art)" 0

echo "a failed npmjs publish with no registry credential fails the job: it landed nowhere"
scenario '{"fail_npmjs_publish": 99}'
module "$TEST_DIR/g" "@clever/g" "1.0.0"
CIRCLE_OIDC_TOKEN_V2=unlisted-oidc run g
check "exit status" "$STATUS" 1
check "says so" "$(grep -c "@clever/g@1.0.0 wasn't published anywhere" "$OUT")" 1

echo "a failed npmjs publish of a public package fails the job: npmjs is its only home"
scenario '{"fail_npmjs_publish": 99}'
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run kayvee
check "exit status" "$STATUS" 1
check "not on npmjs" "$(state '.registries.npmjs | has("kayvee")')" false

echo "npmjs unreachable at first, but already has the version: the registry gets npmjs's copy"
scenario
CIRCLE_OIDC_TOKEN_V2=unlisted-oidc run e
load_state '{npmjs: .registries.npmjs, fail_npmjs_view: 1}'
echo "rebuilt" >"$TEST_DIR/e/index.js"
CIRCLE_OIDC_TOKEN_V2=publisher-oidc run e
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/e"].versions | has("1.0.0")')" true
check "same integrity as npmjs" "$(state '.registries.npmjs["@clever/e"].versions["1.0.0"].integrity == .registries.art["@clever/e"].versions["1.0.0"].integrity')" true

echo "without NPM_TOKEN, an @clever package goes to the registry only, and npmjs isn't contacted"
scenario
NPM_TOKEN="" CIRCLE_OIDC_TOKEN_V2=publisher-oidc run e
check "exit status" "$STATUS" 0
check "in the registry" "$(state '.registries.art["@clever/e"].versions | has("1.0.0")')" true
check "no npmjs requests" "$(state .requests.npmjs)" 0
check "says npmjs is skipped" "$(grep -c 'No NPM_TOKEN' "$OUT")" 1
check "no ~/.npmrc" "$(test -e "$HOME/.npmrc" && echo yes || echo no)" no

echo "the one-argument form publishes to the registry only; an empty quoted token still fails"
scenario
STATUS=0
(cd "$TEST_DIR/e" && PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" CIRCLE_OIDC_TOKEN_V2=publisher-oidc bash "$SCRIPT" "" ./) >"$OUT" 2>&1 || STATUS=$?
check "empty first argument fails, as before" "$STATUS" 1
STATUS=0
(cd "$TEST_DIR/e" && PATH="${SCRIPT_PATH:+$SCRIPT_PATH:}$PATH" CIRCLE_OIDC_TOKEN_V2=publisher-oidc bash "$SCRIPT" ./) >"$OUT" 2>&1 || STATUS=$?
check "one argument: exit status" "$STATUS" 0
check "one argument: in the registry" "$(state '.registries.art["@clever/e"].versions | has("1.0.0")')" true

echo "without NPM_TOKEN, a re-run skips the registry"
NPM_TOKEN="" CIRCLE_OIDC_TOKEN_V2=publisher-oidc run e
check "exit status" "$STATUS" 0
check "says the registry has it" "$(grep -c 'Skipped the registry, @clever/e@1.0.0 already published there' "$OUT")" 1

echo "without NPM_TOKEN, a public package has nowhere to go and fails"
scenario
NPM_TOKEN="" CIRCLE_OIDC_TOKEN_V2=publisher-oidc run kayvee
check "exit status" "$STATUS" 1
check "nothing published" "$(state '.publishes | [.npmjs, .art] | join(",")')" "0,0"

echo
echo "$PASSED passed, $FAILED failed"
((FAILED == 0))
