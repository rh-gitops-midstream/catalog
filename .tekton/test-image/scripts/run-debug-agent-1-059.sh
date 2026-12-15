#!/bin/bash
# Debug run for 1-059_validate_argocd_agent_terminal_streaming, which fails only on OpenShift
# Dedicated: the agent principal restarts and never logs "Starting metrics server" within
# 120s (2026-12-14, rc-1-23-0-5-osd-ocp419-bkw7t). The spec deletes its namespaces when it
# ends and the failure dump has no principal logs, so this runs only that spec and, alongside
# it, collects logs (current and previous containers), pods, events and the principal's
# Deployment/Service from every agent-related namespace every 5s. A summary goes to stdout,
# so it lands in the suite log; the raw snapshots go to /tmp/task-logs/agent-debug.
set -x
# shellcheck source=./lib/load-skip-patterns.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/load-skip-patterns.sh"
# shellcheck source=./lib/dex-copy-oom.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dex-copy-oom.sh"
recover_dex_copy_oom openshift-gitops openshift-gitops-dex-server
export TEST_DIR="${TEST_DIR:-./test/openshift/e2e/ginkgo/sequential}"
export PROCS=1
export TIMEOUT="${TIMEOUT:-60m}"
export GINKGO_FOCUS_FILE='/1-059_validate_argocd_agent_terminal_streaming_test\.go$'
load_ginkgo_skip_patterns /usr/local/config/skip-sequential.txt

OUT=/tmp/task-logs/agent-debug
mkdir -p "$OUT"
set +x
collect() {
  while :; do
    for ns in $(oc get ns -o name 2>/dev/null | sed 's|namespace/||' | grep -E 'principal|agent|cluster-in-hub'); do
      oc get pods,svc,endpoints -n "$ns" -o wide > "$OUT/$ns.objects.txt" 2>&1
      oc get events -n "$ns" --sort-by=.lastTimestamp > "$OUT/$ns.events.txt" 2>&1
      oc get deploy -n "$ns" -o yaml > "$OUT/$ns.deployments.yaml" 2>&1
      for pod in $(oc get pods -n "$ns" -o name 2>/dev/null | sed 's|pod/||'); do
        oc logs -n "$ns" "$pod" --all-containers --timestamps > "$OUT/$ns.$pod.log.tmp" 2>&1 && mv "$OUT/$ns.$pod.log.tmp" "$OUT/$ns.$pod.log"
        oc logs -n "$ns" "$pod" --all-containers --timestamps --previous > "$OUT/$ns.$pod.previous.log.tmp" 2>&1 \
          && mv "$OUT/$ns.$pod.previous.log.tmp" "$OUT/$ns.$pod.previous.log"
        oc describe pod -n "$ns" "$pod" > "$OUT/$ns.$pod.describe.txt" 2>&1
      done
    done
    sleep 5
  done
}
collect &
COLLECTOR=$!

/usr/local/bin/run-e2e-tests.sh
rc=$?

kill "$COLLECTOR" 2>/dev/null; wait "$COLLECTOR" 2>/dev/null
echo
echo "==================== agent debug summary ===================="
for f in "$OUT"/*principal*.describe.txt "$OUT"/*agent*.describe.txt; do
  [[ -f "$f" ]] || continue
  echo "--- $(basename "$f")"
  grep -E 'Image:|State:|Reason:|Exit Code:|Restart Count:|Started:|Finished:|Ready:' "$f"
done
for f in "$OUT"/*.log; do
  [[ -f "$f" ]] || continue
  echo "--- $(basename "$f") (last 150 lines)"
  tail -150 "$f" | grep -v -i -E 'password|token|secret'
done
for f in "$OUT"/*.events.txt; do
  echo "--- $(basename "$f")"; tail -40 "$f"
done
exit $rc
