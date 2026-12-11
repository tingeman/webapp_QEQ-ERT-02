#!/bin/bash
# Tests of the webapp_QEQ-ERT-02 image. Run on the workstation with the docker CLI against a
# built image, from the repository root:
#
#   docker build -t webapp_qeqert02:local .
#   bash tests/run.sh webapp_qeqert02:local
#
# The release build (scripts/build_image.sh in dtu_sus_web_server) runs the same command in
# the checkout of the release ref and writes no bundle unless it exits 0. Works under bash on
# Linux and WSL, and from Git Bash on Windows (Docker Desktop).
#
# * pins: the Dockerfile's ARG PYTHON_IMAGE default is QEQ_PYTHON_IMAGE of compose.pins.env.
# * image: the user is plotly (uid and gid 30000), there is no sudo, the command is gunicorn
#   without --reload, there is a HEALTHCHECK, app/.env.production is in the image, and pip
#   check passes.
# * no data: the app reads four data files from /web_data when it starts (see README.md).
#   With an EMPTY /web_data the worker fails to boot and the container exits, so a deploy
#   without the data is never healthy.
# * smoke: tests/fixtures/make_web_data.py writes a tiny synthetic /web_data (at the paths of
#   app/.env.production, read through config.py in a container of the image). The image is
#   then started with its own command and APP_ENV=production on a private --internal
#   network, with that folder mounted READ-ONLY at /web_data (the app only reads). It must
#   become healthy (its own HEALTHCHECK) and answer 200 on /app/qeq-ert-02/; the page
#   callback must render the home page, the Data Acquisitions page (app1) and the debug page,
#   and the app1 and debug-graph callbacks must answer from the fixture data.
#
# Nothing leaves the workstation. The containers and the network have names starting with a
# unique prefix and are removed at the end, together with the temporary folder, also on
# failure or Ctrl-C. Each test prints "PASS: <name>" or "FAIL: <name>: <reason>". The last line
# is "ALL <n> TESTS PASSED" (exit 0) or "<m> OF <n> TESTS FAILED" (exit 1). Usage errors exit 2.
set -euo pipefail

[ $# -eq 1 ] && [ -n "$1" ] || { echo "Usage: $0 <image>" >&2; exit 2; }
IMAGE="$1"
command -v docker >/dev/null || { echo "docker not found" >&2; exit 2; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "image not found: $IMAGE" >&2; exit 2; }

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
for f in "$REPO_DIR/Dockerfile" "$REPO_DIR/compose.pins.env" "$TESTS_DIR/fixtures/make_web_data.py"; do
  [ -f "$f" ] || { echo "missing $f" >&2; exit 2; }
done

# Git Bash: keep container paths (/web_data, ...) as they are, and give docker Windows paths
# for the host side of bind mounts (see hp below).
export MSYS_NO_PATHCONV=1

PFX="qeq-test-$$"
NET="$PFX-net"
APP="$PFX-app"
PREFIX="/app/qeq-ert-02/"
T="$(mktemp -d "${TMPDIR:-/tmp}/qeq-test.XXXXXX")"
chmod 0755 "$T"
mkdir "$T/empty" "$T/web_data"
chmod 0777 "$T/empty" "$T/web_data"   # writable for uid 30000 (the fixture is written as plotly)

# Host path for a bind mount: unchanged on Linux/WSL, C:/... form under Git Bash
hp() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }

cleanup() {
  local rc=$?
  trap - EXIT
  local ids
  ids="$(docker ps -aq --filter "name=${PFX}-" 2>/dev/null || true)"
  # shellcheck disable=SC2086  # word splitting of the id list is intended
  [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  [ ! -d "$T" ] || rm -rf "$T" 2>/dev/null || echo "WARNING: could not remove $T" >&2
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---- helpers -------------------------------------------------------------------------

fail_t() { echo "$*"; exit 1; }                       # fail the current test (runs in a subshell)
expect() { [ "$2" = "$3" ] || fail_t "$1: expected [$3], got [$2]"; }
contains() { case "$2" in *"$3"*) ;; *) fail_t "$1: output does not contain [$3]: $2" ;; esac; }
lacks() { case "$2" in *"$3"*) fail_t "$1: output contains [$3]: $2" ;; esac; }

PASSED=0 FAILED=0
run_test() {   # run_test <name> <function>
  local name="$1" fn="$2" out rc=0
  out="$($fn 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    PASSED=$((PASSED + 1)); echo "PASS: $name"
  else
    FAILED=$((FAILED + 1)); echo "FAIL: $name: $(printf '%s' "$out" | head -n 12 | sed '2,$s/^/    /')"
  fi
}

# A throwaway container of the image on the test network. Pass -i as the first argument
# when the command reads a script from stdin.
in_net() { docker run --rm --network "$NET" -e PYTHONDONTWRITEBYTECODE=1 "$@"; }

# python in the test network: GET <url>, print "<status> <body>"
HTTP_GET='import sys, urllib.request, urllib.error
try:
    r = urllib.request.urlopen(sys.argv[1], timeout=10); print(r.status, r.read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode()[:300])'

# python in the test network: POST the JSON of argv[2] to the Dash callback URL argv[1],
# print "<status> <body>"
DASH_POST='import sys, urllib.request, urllib.error
req = urllib.request.Request(sys.argv[1], data=sys.argv[2].encode(),
                             headers={"Content-Type": "application/json"})
try:
    r = urllib.request.urlopen(req, timeout=30); print(r.status, r.read().decode())
except urllib.error.HTTPError as e:
    print(e.code, e.read().decode()[:300])'

dash_post() { in_net "$IMAGE" python -c "$DASH_POST" "http://$APP:8050${PREFIX}_dash-update-component" "$1"; }

# ---- pins and image ------------------------------------------------------------------

t_pins() {
  local arg pin
  arg="$(sed -n 's/\r$//; s/^ARG PYTHON_IMAGE=//p' "$REPO_DIR/Dockerfile")"
  pin="$(sed -n 's/\r$//; s/^QEQ_PYTHON_IMAGE=//p' "$REPO_DIR/compose.pins.env")"
  [ -n "$arg" ] || fail_t "no ARG PYTHON_IMAGE default in the Dockerfile"
  case "$arg" in *@sha256:*) ;; *) fail_t "ARG PYTHON_IMAGE is not pinned by digest: $arg" ;; esac
  expect "Dockerfile ARG PYTHON_IMAGE vs compose.pins.env QEQ_PYTHON_IMAGE" "$arg" "$pin"
}

t_image_config() {
  local user cmd hc
  user="$(docker image inspect -f '{{.Config.User}}' "$IMAGE")"
  cmd="$(docker image inspect -f '{{json .Config.Cmd}}' "$IMAGE")"
  hc="$(docker image inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Test}}{{end}}' "$IMAGE")"
  expect "image user" "$user" "plotly"
  expect "image command" "$cmd" '["gunicorn","-b","0.0.0.0:8050","index:server"]'
  lacks "image command" "$cmd" "--reload"
  contains "HEALTHCHECK" "$hc" "http://127.0.0.1:8050${PREFIX}"
}

t_image_runtime() {
  local out
  out="$(docker run --rm --network none --name "$PFX-img" "$IMAGE" sh -c \
    'echo "ids $(id -u):$(id -g)"; if command -v sudo >/dev/null; then echo "sudo present"; else echo "sudo absent"; fi
     test -d /web_data && echo "web_data present"
     test -f /var/www/app/.env.production && echo "env.production present"
     pip check 2>&1 && echo "pip check ok"' 2>&1)" || true
  contains "uid/gid" "$out" "ids 30000:30000"
  contains "sudo" "$out" "sudo absent"
  contains "/web_data in the image" "$out" "web_data present"
  contains "app/.env.production in the image" "$out" "env.production present"
  contains "pip check" "$out" "pip check ok"
}

# ---- without data ----------------------------------------------------------------------

t_no_data() {
  local cid n=120 status logs   # up to 60 s
  cid="$(docker run -d --name "$PFX-nodata" --network none -e APP_ENV=production \
    -v "$(hp "$T/empty"):/web_data:ro" "$IMAGE")"
  while [ "$n" -gt 0 ]; do
    status="$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' "$cid" 2>/dev/null || echo gone)"
    case "$status" in
      exited*) break ;;
      "running healthy") fail_t "healthy with an empty /web_data" ;;
    esac
    sleep 0.5; n=$((n - 1))
  done
  logs="$(docker logs "$cid" 2>&1 || true)"
  case "$status" in exited*) ;; *) fail_t "still $status after 60 s with an empty /web_data" ;; esac
  contains "log with an empty /web_data" "$logs" "Worker failed to boot"
  contains "log with an empty /web_data" "$logs" "FileNotFoundError"
}

# ---- smoke ---------------------------------------------------------------------------

SMOKE_OK=0
make_fixture() {
  # As uid 30000 with the image's config.py and app/.env.production; umask 0 so that the
  # host user can remove the files afterwards.
  docker run --rm --name "$PFX-fixture" --network none -e APP_ENV=production -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$(hp "$T/web_data"):/web_data" -v "$(hp "$TESTS_DIR/fixtures"):/fixtures:ro" \
    "$IMAGE" sh -c 'umask 0000 && python /fixtures/make_web_data.py' || return 1
}

start_app() {
  make_fixture || { echo "fixture not written"; return 1; }
  docker network create --internal "$NET" >/dev/null || return 1
  docker run -d --name "$APP" --network "$NET" -e APP_ENV=production \
    -v "$(hp "$T/web_data"):/web_data:ro" "$IMAGE" >/dev/null || return 1
  local n=240 status   # 120 s, the HEALTHCHECK start period
  while [ "$n" -gt 0 ]; do
    status="$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' "$APP" 2>/dev/null || echo "gone")"
    case "$status" in
      "running healthy") return 0 ;;
      running*) ;;
      *) break ;;
    esac
    sleep 0.5; n=$((n - 1))
  done
  echo "app container not healthy (state: $status). Last log lines:"
  docker logs --tail 30 "$APP" 2>&1 || true
  return 1
}

t_healthy() {
  [ "$SMOKE_OK" -eq 1 ] || fail_t "$START_OUT"
}

t_page() {
  [ "$SMOKE_OK" -eq 1 ] || fail_t "app not started"
  local out
  out="$(in_net "$IMAGE" python -c "$HTTP_GET" "http://$APP:8050${PREFIX}")"
  expect "GET ${PREFIX} status" "${out%% *}" "200"
  contains "GET ${PREFIX}" "$out" "_dash-config"
}

# The page callback (index.py render_page_content) for a pathname
page_body() {
  printf '{"output":"page-content.children","outputs":{"id":"page-content","property":"children"},"inputs":[{"id":"url","property":"pathname","value":"%s"}],"changedPropIds":["url.pathname"]}' "$1"
}

t_pages() {
  [ "$SMOKE_OK" -eq 1 ] || fail_t "app not started"
  local out
  out="$(dash_post "$(page_body "$PREFIX")")"
  expect "home page status" "${out%% *}" "200"
  contains "home page" "$out" "Welcome to the QEQ-ERT-02 explorer"
  out="$(dash_post "$(page_body "${PREFIX}app1")")"
  expect "app1 page status" "${out%% *}" "200"
  contains "app1 page" "$out" "ERT-viewer-slider"
  contains "app1 page (first fixture date)" "$out" "2024-07-01"
  out="$(dash_post "$(page_body "${PREFIX}debug")")"
  expect "debug page status" "${out%% *}" "200"
  contains "debug page" "$out" "QEQ-ERT-02 Debug information"
}

t_app1_callback() {
  [ "$SMOKE_OK" -eq 1 ] || fail_t "app not started"
  local out
  # The "next" button from the first acquisition (app1.py populate_image)
  out="$(dash_post '{"output":"..ERT-viewer-datepicker.date...ERT-viewer-slider.value...ERT-viewer-img-placeholder.children...ERT-viewer-datapoints-stats.children...ERT-viewer-duration-stats.children...ERT-viewer-batvolt-stats.children..","outputs":[{"id":"ERT-viewer-datepicker","property":"date"},{"id":"ERT-viewer-slider","property":"value"},{"id":"ERT-viewer-img-placeholder","property":"children"},{"id":"ERT-viewer-datapoints-stats","property":"children"},{"id":"ERT-viewer-duration-stats","property":"children"},{"id":"ERT-viewer-batvolt-stats","property":"children"}],"inputs":[{"id":"ERT-viewer-datepicker","property":"date","value":"2024-07-01"},{"id":"ERT-viewer-slider","property":"drag_value","value":0},{"id":"ERT-viewer-prev","property":"n_clicks","value":0},{"id":"ERT-viewer-next","property":"n_clicks","value":1}],"changedPropIds":["ERT-viewer-next.n_clicks"]}')"
  expect "app1 callback status" "${out%% *}" "200"
  contains "app1 callback date" "$out" '"date":"2024-07-02"'
  contains "app1 callback datapoints" "$out" "101"
  contains "app1 callback duration" "$out" "02h 30min"
  contains "app1 callback battery" "$out" "12.0V - 13.3V"
}

t_debug_callback() {
  [ "$SMOKE_OK" -eq 1 ] || fail_t "app not started"
  local out
  # The time range dropdown of the debug page (app_debug_page.py update_graph)
  out="$(dash_post '{"output":"..battery_voltage.figure...debug-pane.children..","outputs":[{"id":"battery_voltage","property":"figure"},{"id":"debug-pane","property":"children"}],"inputs":[{"id":"xrange-dropdown","property":"value","value":"2d"}],"changedPropIds":["xrange-dropdown.value"]}')"
  expect "debug graph callback status" "${out%% *}" "200"
  contains "debug graph callback" "$out" "Supply voltage [V]"
}

# ---- run -----------------------------------------------------------------------------

run_test "pins: Dockerfile ARG PYTHON_IMAGE = compose.pins.env QEQ_PYTHON_IMAGE" t_pins
run_test "image: user plotly, gunicorn without --reload, HEALTHCHECK on ${PREFIX}" t_image_config
run_test "image: uid/gid 30000, no sudo, /web_data, .env.production, pip check" t_image_runtime
run_test "no data: with an empty /web_data the app does not start" t_no_data

START_OUT="$(start_app 2>&1)" && SMOKE_OK=1 || true
run_test "smoke: healthy with the synthetic /web_data (read-only)" t_healthy
run_test "smoke: GET ${PREFIX} is 200" t_page
run_test "smoke: home, app1 and debug pages render" t_pages
run_test "smoke: app1 callback answers from the fixture data" t_app1_callback
run_test "smoke: debug graph callback answers" t_debug_callback

TOTAL=$((PASSED + FAILED))
if [ "$FAILED" -eq 0 ]; then
  echo "ALL $TOTAL TESTS PASSED"
else
  echo "$FAILED OF $TOTAL TESTS FAILED"
  exit 1
fi
