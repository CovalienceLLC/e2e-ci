#!/usr/bin/env bash
#
# Copyright (c) 2026 Covalience LLC. All rights reserved.
# Proprietary and confidential. Licensed for execution by authorized licensees
# only, under a separate agreement with Covalience LLC. See LICENSE.
#
# Covalience E2E test runner — the single step a client drops into any Linux CI
# runner (GitHub Actions, GitLab, Bitbucket, Azure Pipelines, …). It needs only
# bash, curl, jq and docker.
#
# It asks the auth service for short-lived pull credentials using the client's license
# key, logs in, pulls the client's image, and runs the tests — writing JUnit
# reports to a results folder the CI can publish.
#
# Required environment:
#   RR_AUTH_URL        the auth Function URL
#   RR_LICENSE_KEY       the license key issued to this client
#   TEST_BASE_URL         the application under test
#   RR_ROLE_CREDENTIALS      role_credentials.json content (inline JSON), OR
#   RR_ROLE_CREDENTIALS_FILE path to a role_credentials.json file
#
# Optional environment:
#   RR_TEST_MODE     auto | all-stories | story | smoke | regression   (default: auto)
#                    auto lets the image pick the run from TEST_RUN_MODE: unset runs every
#                    story (as all-stories does), smoke or regression runs that suite.
#                    all-stories runs every story, one at a time, in automation order,
#                    each with its own config — the same as `npm run test:all-stories`.
#   TEST_RUN_MODE    smoke | regression, read in auto mode; leave unset to run every
#                    story. Forwarded into the container when set.
#   RR_IMAGE_TAG     image tag to pull             (default: stable)
#   RR_RESULTS_DIR   where JUnit lands on the host (default: ./e2e-results)
#   RR_TEST_ARGS     extra args passed to the test command
#                    (e.g. --workers=4; all-stories and auto accept --stories=<id>,<id>)
#   TEST_BROWSERS     chromium | firefox | webkit (comma-separated)
#   RR_PASS_ENV      comma-separated names of environment variables to forward into
#                    the test container (e.g. S3_UPLOAD_ENABLED,S3_BUCKET,AWS_REGION).
#                    Only the names go on the command line; unset variables are skipped.
#   RR_REPORTERS     Playwright reporters (default: junit,list; config in auto and
#                    all-stories modes). "config" passes no --reporter, so the image's
#                    own config reporters (e.g. S3 upload) run.
#   RR_SAVE_REPORTS  true | false (default: false; true in auto and all-stories modes
#                    when RR_REPORTERS is unset). When true, the run's report folder
#                    (report.json, screenshots, videos) is saved to <RR_RESULTS_DIR>/suite-reports.
set -euo pipefail

# ---- inputs ----------------------------------------------------------------
: "${RR_AUTH_URL:?set RR_AUTH_URL (the auth Function URL)}"
: "${RR_LICENSE_KEY:?set RR_LICENSE_KEY}"
: "${TEST_BASE_URL:?set TEST_BASE_URL (the application under test)}"

IMAGE_TAG="${RR_IMAGE_TAG:-stable}"
TEST_MODE="${RR_TEST_MODE:-auto}"
RESULTS_DIR="${RR_RESULTS_DIR:-$PWD/e2e-results}"
REPORTERS="${RR_REPORTERS:-junit,list}"

for bin in curl jq docker; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: missing dependency: $bin" >&2; exit 1; }
done

# role_credentials.json: inline JSON or an existing file.
TMP_FILES=()
if [ -n "${RR_ROLE_CREDENTIALS_FILE:-}" ]; then
  ROLE_CREDS_FILE="$RR_ROLE_CREDENTIALS_FILE"
  [ -f "$ROLE_CREDS_FILE" ] || { echo "ERROR: RR_ROLE_CREDENTIALS_FILE not found: $ROLE_CREDS_FILE" >&2; exit 1; }
elif [ -n "${RR_ROLE_CREDENTIALS:-}" ]; then
  ROLE_CREDS_FILE="$(mktemp)"
  TMP_FILES+=("$ROLE_CREDS_FILE")
  printf '%s' "$RR_ROLE_CREDENTIALS" > "$ROLE_CREDS_FILE"
else
  echo "ERROR: set RR_ROLE_CREDENTIALS (inline JSON) or RR_ROLE_CREDENTIALS_FILE (path)" >&2
  exit 1
fi

REGISTRY=""
cleanup() {
  [ -n "$REGISTRY" ] && docker logout "$REGISTRY" >/dev/null 2>&1 || true
  for f in "${TMP_FILES[@]:-}"; do [ -n "${f:-}" ] && rm -f "$f"; done
}
trap cleanup EXIT

# ---- 1. pull credentials from the auth service -----------------------------------
echo "==> Requesting pull credentials from auth service"
resp="$(curl -fsS -H "X-License-Key: ${RR_LICENSE_KEY}" "$RR_AUTH_URL")" \
  || { echo "ERROR: auth request failed (check RR_AUTH_URL and that the key is active)" >&2; exit 1; }

REGISTRY="$(jq -re '.registry'   <<<"$resp")"
REPOSITORY="$(jq -re '.repository' <<<"$resp")"
USERNAME="$(jq -re '.username'   <<<"$resp")"
IMAGE="${REGISTRY}/${REPOSITORY}:${IMAGE_TAG}"

# ---- 2. docker login (password via stdin, never printed or stored) ----------
echo "==> Logging in to ${REGISTRY}"
jq -re '.password' <<<"$resp" \
  | docker login --username "$USERNAME" --password-stdin "$REGISTRY" >/dev/null \
      2> >(grep -Ev 'credentials are stored unencrypted|credential helper to remove|docs.docker.com/go/credential-store' >&2)
resp=""   # drop the credentials from memory once used

# ---- 3. pull the image -----------------------------------------------------
echo "==> Pulling ${IMAGE}"
docker pull "$IMAGE"

# ---- 4. run the tests ------------------------------------------------------
case "$TEST_MODE" in
  auto)        CMD=(run) ;;          # the image picks: TEST_RUN_MODE unset -> all stories, smoke, regression
  all-stories) CMD=(all-stories) ;;
  story)       CMD=(test) ;;
  smoke)       CMD=(smoke) ;;
  regression)  CMD=(regression) ;;
  *) echo "ERROR: invalid RR_TEST_MODE: $TEST_MODE (auto|all-stories|story|smoke|regression)" >&2; exit 1 ;;
esac
# all-stories runs one Playwright run per story, so a single junit.xml would keep only the
# last story: use the image's config reporters, as a local run does, and keep its reports.
# auto may run every story too (the image's TEST_RUN_MODE decides), so it does the same.
if { [ "$TEST_MODE" = "all-stories" ] || [ "$TEST_MODE" = "auto" ]; } && [ -z "${RR_REPORTERS:-}" ]; then
  REPORTERS="config"
  RR_SAVE_REPORTS="${RR_SAVE_REPORTS:-true}"
fi
if [ "$REPORTERS" != "config" ]; then
  CMD+=(--reporter="$REPORTERS")
fi
if [ -n "${RR_TEST_ARGS:-}" ]; then
  # shellcheck disable=SC2206
  EXTRA=($RR_TEST_ARGS)
  CMD+=("${EXTRA[@]}")
fi

# Forward the variables named in RR_PASS_ENV into the container. Only the NAME goes on
# the command line (-e NAME), so secret values never show up in the process list or CI log.
PASS_ENV_ARGS=()
if [ -n "${RR_PASS_ENV:-}" ]; then
  IFS=',' read -ra pass_env_names <<<"$RR_PASS_ENV"
  for name in "${pass_env_names[@]}"; do
    name="${name// /}"
    [ -n "$name" ] || continue
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "ERROR: invalid name in RR_PASS_ENV: $name" >&2; exit 1; }
    if [ -n "${!name:-}" ]; then
      PASS_ENV_ARGS+=(-e "$name")
    fi
  done
fi

mkdir -p "$RESULTS_DIR"

# Optionally keep the container's report folder on the host (it is otherwise lost with --rm).
SAVE_REPORTS_ARGS=()
if [ "${RR_SAVE_REPORTS:-false}" = "true" ]; then
  mkdir -p "$RESULTS_DIR/suite-reports"
  SAVE_REPORTS_ARGS=(-v "$RESULTS_DIR/suite-reports":/app/suite-reports)
fi

echo "==> Running tests (mode: ${TEST_MODE}${TEST_RUN_MODE:+, TEST_RUN_MODE=${TEST_RUN_MODE}})"
set +e
docker run --rm \
  -e CI=true \
  -e HEADLESS=true \
  -e TEST_BASE_URL="$TEST_BASE_URL" \
  ${TEST_BROWSERS:+-e TEST_BROWSERS="$TEST_BROWSERS"} \
  ${TEST_RUN_MODE:+-e TEST_RUN_MODE} \
  ${PASS_ENV_ARGS[@]+"${PASS_ENV_ARGS[@]}"} \
  -e PLAYWRIGHT_JUNIT_OUTPUT_NAME=/app/test-output/junit.xml \
  -v "$ROLE_CREDS_FILE":/app/role_credentials.json:ro \
  -v "$RESULTS_DIR":/app/test-output \
  ${SAVE_REPORTS_ARGS[@]+"${SAVE_REPORTS_ARGS[@]}"} \
  "$IMAGE" "${CMD[@]}"
code=$?
set -e

if [ "$REPORTERS" = "config" ]; then
  echo "==> Finished (exit ${code}). Reports in ${RESULTS_DIR}/suite-reports"
else
  echo "==> Finished (exit ${code}). JUnit report in ${RESULTS_DIR}/junit.xml"
fi
exit "$code"