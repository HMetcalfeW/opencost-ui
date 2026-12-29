#!/usr/bin/env bash
# Runs the report builder's own request code against a running OpenCost, once for
# each filter, and records what it sends and what OpenCost answers.
#
#   ./reproduce.sh before   the UI's main branch at 6f832194
#   ./reproduce.sh after    this pull request's branch
#   ./reproduce.sh clean    remove what the script installed
#
# Needs Docker, kind, kubectl, helm, jq, curl, git, and Node 20 or later with npm.
# It creates a kind cluster called $CLUSTER if there is none, and touches no other cluster.
# Set IMAGE to use another OpenCost image that the cluster can get.
set -euo pipefail
cd "$(dirname "$0")"
CLUSTER=${CLUSTER:-opencost-demo}
UI_REPO=https://github.com/HMetcalfeW/opencost-ui.git
BEFORE=6f832194
BRANCH=fix/report-filter-names
CHART_VERSION=2.5.37
NS=opencost
APP=demo
k() { kubectl --context "kind-$CLUSTER" "$@"; }
h() { helm --kube-context "kind-$CLUSTER" "$@"; }
clean() {
  h uninstall opencost -n "$NS" --wait >/dev/null 2>&1 || true
  k delete namespace "$NS" "$APP" --ignore-not-found --wait >/dev/null
}

mode=${1:-}
case "$mode" in
  before | after) ;;
  clean) clean; echo "Removed. To delete the cluster too: kind delete cluster --name $CLUSTER"; exit ;;
  *) sed -n '2,/^set/{/^#/p;}' "$0"; exit 2 ;;
esac
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)' ||
  { echo "Node 20 or later is needed" >&2; exit 1; }

# The UI source for this run, with its dependencies.
src=src/$mode
[ -d "$src/.git" ] || git clone -q "$UI_REPO" "$src"
git -C "$src" fetch -q origin
if [ "$mode" = before ]; then
  git -C "$src" checkout -q --detach "$BEFORE"
else
  git -C "$src" checkout -q --detach "origin/$BRANCH"
fi
commit=$(git -C "$src" rev-parse HEAD)
(cd "$src" && npm ci --ignore-scripts --no-audit --no-fund --loglevel=error >/dev/null)

image=()
[ -z "${IMAGE:-}" ] || image=(--set "opencost.exporter.image.fullImageName=$IMAGE")

kind get clusters 2>/dev/null | grep -x "$CLUSTER" >/dev/null || kind create cluster --name "$CLUSTER"
clean
out=out/$mode
rm -rf "$out"
mkdir -p "$out"
k apply -f demo.yaml >/dev/null
k -n "$APP" rollout status deploy/web --timeout=180s >/dev/null
k -n "$APP" rollout status deploy/web-2 --timeout=180s >/dev/null
k -n "$APP" rollout status statefulset/db --timeout=180s >/dev/null
k -n "$APP" rollout status daemonset/agent --timeout=180s >/dev/null
k -n "$APP" wait --for=condition=Ready pod -l app.kubernetes.io/name=import --timeout=180s >/dev/null

# Cloud costs are turned on only so that OpenCost answers cloud cost requests.
# No billing export is configured, so it has no cloud cost data.
h install opencost opencost --repo https://opencost.github.io/opencost-helm-chart --version "$CHART_VERSION" \
  -n "$NS" --create-namespace ${image[@]+"${image[@]}"} \
  --set opencost.exporter.collectorDataSource.enabled=true \
  --set opencost.prometheus.internal.enabled=false \
  --set opencost.ui.enabled=false \
  --set opencost.cloudCost.enabled=true \
  --set opencost.exporter.resources.limits.memory=384Mi >/dev/null
k -n "$NS" rollout status deploy/opencost --timeout="${WAIT:-180}s" >/dev/null ||
  echo "OpenCost did not become ready"

work=$(mktemp -d)
pf_pid=
stop() {
  [ -z "$pf_pid" ] || { kill "$pf_pid" 2>/dev/null; wait "$pf_pid" 2>/dev/null; } || true
  rm -rf "$work"
}
trap stop EXIT
pod=$(k -n "$NS" get pods -o name | tail -1)
kubectl --context "kind-$CLUSTER" -n "$NS" port-forward "$pod" :9003 >"$work/forward" 2>&1 &
pf_pid=$!
url=
for _ in $(seq 60); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$work/forward")
  [ -n "$port" ] && url=http://127.0.0.1:$port && break
  sleep 1
done

# Waits until OpenCost has allocation data for every demo pod.
wanted=$(k -n "$APP" get pods -o name | sed 's|^pod/||')
for _ in $(seq 90); do
  listed=$(curl -s -m 30 "$url/allocation/compute?window=today&aggregate=pod&filter=namespace%3A%22$APP%22" |
    jq -r '[.data[]? | keys[]] | unique[]' 2>/dev/null || true)
  missing=
  for name in $wanted; do
    grep -qxF "$name" <<<"$listed" || missing="$missing $name"
  done
  [ -z "$missing" ] && break
  sleep 3
done
[ -z "$missing" ] || { echo "no allocation data for:$missing" >&2; exit 1; }
# One more collector scrape, so that controller, service and label data are all in.
sleep 35

{
  echo "OpenCost UI, $mode the change (opencost/opencost-ui#355)"
  echo "UI commit: $commit"
  echo "chart: opencost $CHART_VERSION"
  k -n "$NS" get deploy opencost -o jsonpath='OpenCost image: {.spec.template.spec.containers[0].image}{"\n"}'
  k -n "$NS" get pods -o jsonpath='image ID: {.items[0].status.containerStatuses[0].imageID}{"\n"}'
  echo "demo pods:"
  k -n "$APP" get pods -o name | sed 's|^pod/|  |'
  node ui-requests.mjs "$src" "$url" "$out"
} | tee "$out/result.txt"
