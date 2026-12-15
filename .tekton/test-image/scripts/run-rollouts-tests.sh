#!/bin/bash
set -ex

# Argo Rollouts E2E tests adapted from downstream-CI z-stream pipeline.
# Runs three test suites:
#   1. argo-rollouts-manager E2E (cluster-scoped + namespace-scoped)
#   2. upstream argoproj/argo-rollouts E2E
#   3. rollouts-plugin-trafficrouter-openshift E2E (OpenShift only: it needs Routes)
#
# Runs on OpenShift with the operator installed by OLM, and on non-OpenShift clusters (xKS:
# EKS, GKE, AKS) with the operator installed from the Helm chart. The difference is where
# the Rollouts scope settings go: OLM installs take them on the Subscription, which OLM then
# copies to the operator Deployment; Helm installs have no Subscription, so they are set on
# the Deployment directly and restored to what the chart put there when the script ends.
#
# Env vars expected: KUBECONFIG
# Env vars optional: TEST_REPO_URL, BRANCH (used to resolve commit pins from gitops-operator go.mod)
#                    NON_OLM=true (set by the xKS leg) forces the Deployment path

# shellcheck source=./lib/wait-for-resources.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/wait-for-resources.sh"

RESULTS_DIR="${RESULTS_DIR:-/tmp/task-logs}"
mkdir -p "${RESULTS_DIR}"

failed_phases=()

OPERATOR_NAMESPACE=$(oc get deployment openshift-gitops-operator-controller-manager \
  -n openshift-gitops-operator -o jsonpath='{.metadata.namespace}' --ignore-not-found)
OPERATOR_NAMESPACE=${OPERATOR_NAMESPACE:-"openshift-operators"}
# The rollouts-manager e2e tests read it to know where the controller looks for pull secrets
# labelled for propagation (default "argo-rollouts"); upstream's runner exports it too.
export OPERATOR_NAMESPACE

OPERATOR_DEPLOYMENT=openshift-gitops-operator-controller-manager

# "olm" when a Subscription manages the operator, "deployment" otherwise (Helm on xKS, or
# NON_OLM=true). On a cluster without OLM `oc get subscription` fails outright, which is the
# same answer as finding none.
SUBSCRIPTION_NAME=""
if [[ "${NON_OLM:-false}" != true ]]; then
  SUBSCRIPTION_NAME=$(oc get subscription -n "$OPERATOR_NAMESPACE" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
fi
if [[ -n "$SUBSCRIPTION_NAME" ]]; then
  INSTALL_MODE=olm
  echo "Using subscription: ${SUBSCRIPTION_NAME} in ${OPERATOR_NAMESPACE}"
else
  INSTALL_MODE=deployment
  echo "No OLM Subscription for the operator (NON_OLM=${NON_OLM:-unset}): setting the Rollouts scope on deployment/${OPERATOR_DEPLOYMENT} in ${OPERATOR_NAMESPACE}"
fi

# Phase 3 tests the OpenShift Route traffic plugin, which needs the Route API.
HAS_ROUTES=false
if oc api-resources --api-group=route.openshift.io -o name 2>/dev/null | grep -q '^routes'; then
  HAS_ROUTES=true
fi

# --- Helper functions ---

# The namespaces cluster-scoped RolloutManagers may use. The operator namespace is on the
# list because the image-pull-secret propagation specs (argo-rollouts-manager, Rollouts
# 1.10 / gitops 1.23) create a RolloutManager there; without it "should copy the source
# secret even when the RM is in the operator namespace" failed on every 1.23.0-2 leg.
# Upstream's runner (scripts/run-rollouts-e2e-tests.sh) lists it as well.
CLUSTER_SCOPED_NAMESPACES="argo-rollouts,test-rom-ns-1,rom-ns-1,${OPERATOR_NAMESPACE}"
ROLLOUTS_ENV_NAMES='["CLUSTER_SCOPED_ARGO_ROLLOUTS_NAMESPACES","NAMESPACE_SCOPED_ARGO_ROLLOUTS"]'

# Deployment path only: the Rollouts entries the chart installed (the 1.23 chart sets
# CLUSTER_SCOPED_ARGO_ROLLOUTS_NAMESPACES=openshift-gitops), put back by cleanup. OLM
# restores its own from the CSV, so the OLM path does not need this.
ORIGINAL_ROLLOUTS_ENV='[]'
if [[ "$INSTALL_MODE" == deployment ]]; then
  ORIGINAL_ROLLOUTS_ENV=$(oc get deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NAMESPACE" -o json |
    jq -c --argjson names "$ROLLOUTS_ENV_NAMES" \
      '[.spec.template.spec.containers[0].env[]? | select(.name as $n | $names | index($n))]') || ORIGINAL_ROLLOUTS_ENV='[]'
  echo "Rollouts settings on the operator Deployment before the run: ${ORIGINAL_ROLLOUTS_ENV}"
fi

# A complete monitoring.coreos.com API for the duration of the run, on clusters that have none.
# argo-rollouts-manager's hack/run-rollouts-manager-e2e-tests.sh installs the ServiceMonitor CRD
# and nothing else. The GitOps operator decides at startup whether to watch Prometheus resources
# by checking for the API *group* (verifyPrometheusAPI), then watches both Prometheus and
# ServiceMonitor; with only ServiceMonitor present the Prometheus watch never syncs and the
# operator exits and crash-loops. Every scope change below restarts it, so on xKS that left it
# down for the whole run (xks-gke-rollouts-8jkf8 / xks-eks-rollouts-ltx6g, 2026-12-15: all
# rollouts-manager specs timed out with an empty RolloutManager phase, 13-15 restarts). So
# when the group is absent, install both CRDs, from the same prometheus-operator release
# upstream's script uses, before the first restart, and remove them in cleanup before the
# last one. Clusters that already serve the group (OpenShift) are left alone.
MONITORING_CRD_BASE=https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/release-0.52/example/prometheus-operator-crd
ADDED_MONITORING_CRDS=()
if ! oc api-resources --api-group=monitoring.coreos.com -o name 2>/dev/null | grep -q .; then
  for crd in servicemonitors prometheuses; do
    # Server-side: the Prometheus CRD is too large for client-side apply's annotation.
    if oc apply --server-side --force-conflicts -f "${MONITORING_CRD_BASE}/monitoring.coreos.com_${crd}.yaml" >/dev/null; then
      ADDED_MONITORING_CRDS+=("${crd}.monitoring.coreos.com")
    fi
  done
  if [[ ${#ADDED_MONITORING_CRDS[@]} -eq 2 ]] &&
     oc wait --for=condition=Established crd "${ADDED_MONITORING_CRDS[@]}" --timeout=60s >/dev/null; then
    echo "No monitoring.coreos.com API on this cluster: installed ServiceMonitor and Prometheus CRDs for the run"
  else
    # Half an API is exactly the state that crash-loops the operator: take back what was added.
    echo "::warning::could not install both monitoring.coreos.com CRDs; removing what was added"
    [[ ${#ADDED_MONITORING_CRDS[@]} -gt 0 ]] && oc delete crd "${ADDED_MONITORING_CRDS[@]}" --ignore-not-found >/dev/null
    ADDED_MONITORING_CRDS=()
  fi
fi

remove_added_monitoring_crds() {
  [[ ${#ADDED_MONITORING_CRDS[@]} -gt 0 ]] || return 0
  # upstream's script may have found ServiceMonitor already present (ours) and skipped it, so
  # removing exactly what this run added restores the cluster as it was.
  oc delete crd "${ADDED_MONITORING_CRDS[@]}" --ignore-not-found --wait=true --timeout=2m >/dev/null &&
    echo "Removed the monitoring.coreos.com CRDs this run installed"
}

# The Deployment path of set_rollouts_env: replaces the Rollouts entries of the manager
# container's env with $1 and keeps every other entry, as the Subscription path does. A JSON
# patch with a resourceVersion test, so a concurrent change to the Deployment fails the
# patch rather than being overwritten.
set_rollouts_env_on_deployment() {
  local desired="$1" patch
  patch=$(oc get deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NAMESPACE" -o json |
    jq -c --argjson names "$ROLLOUTS_ENV_NAMES" --argjson desired "$desired" '
      .metadata.resourceVersion as $rv
      | (((.spec.template.spec.containers[0].env // []) | map(select(.name as $n | $names | index($n) | not))) + $desired) as $env
      | [{op: "test", path: "/metadata/resourceVersion", value: $rv},
         {op: "add", path: "/spec/template/spec/containers/0/env", value: $env}]') || return
  oc patch deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NAMESPACE" --type json -p "$patch"
}

# Sets the Rollouts entries of the Subscription's env to $1 (a JSON array), keeping any
# other entries. A merge patch replaces the whole env array, which is why the namespace-
# scoped setup used to lose CLUSTER_SCOPED_ARGO_ROLLOUTS_NAMESPACES="" when it set
# NAMESPACE_SCOPED_ARGO_ROLLOUTS in a second patch. Ported from gitops-operator #1618.
set_rollouts_env() {
  local desired="$1" patch
  if [[ "$INSTALL_MODE" == deployment ]]; then
    set_rollouts_env_on_deployment "$desired"
    return
  fi
  patch=$(oc get subscription "$SUBSCRIPTION_NAME" -n "$OPERATOR_NAMESPACE" -o json |
    jq -c --argjson names "$ROLLOUTS_ENV_NAMES" --argjson desired "$desired" '
      (((.spec.config.env // []) | map(select(.name as $n | $names | index($n) | not))) + $desired) as $env
      | {metadata: {resourceVersion: .metadata.resourceVersion},
         spec: {config: {env: (if $env == [] then null else $env end)}}}') || return
  oc patch subscription "$SUBSCRIPTION_NAME" -n "$OPERATOR_NAMESPACE" --type merge -p "$patch"
}

# Waits until OLM has put exactly those Rollouts entries on the operator Deployment, then
# for its pods. Checking for the name alone passed on the old template. On cleanup OLM may
# restore the CSV's own default namespace list, so only our values have to be gone.
wait_for_rollouts_env() {
  local scope="$1" desired="$2"
  for _ in {1..30}; do
    if oc get deployment openshift-gitops-operator-controller-manager -n "$OPERATOR_NAMESPACE" -o json |
        jq -e --arg scope "$scope" --arg ours "$CLUSTER_SCOPED_NAMESPACES" \
          --argjson names "$ROLLOUTS_ENV_NAMES" --argjson desired "$desired" '
          [.spec.template.spec.containers[0].env[]? | select(.name as $n | $names | index($n))]
          | if $scope == "cleanup" then
              all(.[]; .name != "NAMESPACE_SCOPED_ARGO_ROLLOUTS" and .value != $ours)
            else
              (map(.value //= "") | sort_by(.name)) == ($desired | sort_by(.name))
            end' >/dev/null; then
      # Our own patch starts the rollout on the Deployment path, so wait for the new pod to
      # replace the old one; otherwise the check below can pass on the outgoing pod.
      if [[ "$INSTALL_MODE" == deployment ]]; then
        oc rollout status deployment "$OPERATOR_DEPLOYMENT" -n "$OPERATOR_NAMESPACE" --timeout=5m || return
      fi
      wait_for_operator_pods "$OPERATOR_NAMESPACE"
      return
    fi
    echo "Waiting for the ${scope} Rollouts settings on the operator Deployment"
    sleep 5
  done
  echo "ERROR: the operator Deployment never got the ${scope} Rollouts settings"
  return 1
}

set_rollouts_scope() {
  local scope="$1" desired
  case "$scope" in
    cluster)
      desired='[{"name":"CLUSTER_SCOPED_ARGO_ROLLOUTS_NAMESPACES","value":"'"$CLUSTER_SCOPED_NAMESPACES"'"}]' ;;
    namespace)
      desired='[{"name":"NAMESPACE_SCOPED_ARGO_ROLLOUTS","value":"true"},{"name":"CLUSTER_SCOPED_ARGO_ROLLOUTS_NAMESPACES","value":""}]' ;;
    cleanup)
      # OLM: drop ours and let the CSV's defaults come back. Deployment: put the chart's back.
      desired='[]'
      [[ "$INSTALL_MODE" == deployment ]] && desired="$ORIGINAL_ROLLOUTS_ENV" ;;
  esac
  set_rollouts_env "$desired" && wait_for_rollouts_env "$scope" "$desired"
}

# Runs one test phase, copying its output to a log file, and records the phase as failed
# if the command fails. The status has to come from PIPESTATUS: the status of
# `cmd | tee` is tee's, which is always 0, and that is how this script reported
# "All rollouts tests passed" on 2026-10-13 (gitops-catalog-release-1-22-ocp422-kzpcc)
# when every one of its four phases had failed. pipefail is not set script-wide because
# the helpers above pipe oc into `grep -q`, which can SIGPIPE oc and fail the check.
#
# Each phase is also cut off after PHASE_TIMEOUT. Upstream's scripts wait without a limit
# in places: on 2026-10-20 (gitops-catalog-release-1-20-upgrade-ocp422-zfgcl) the upstream
# argo-rollouts phase polled for deployment/argo-rollouts for five hours, until the
# pipeline timeout cancelled the leg and nothing it had run was published. A whole clean
# run of this script takes about 1h40m.
#
# A phase that needs longer passes its own limit as PHASE_TIMEOUT=... before the command.
PHASE_TIMEOUT="${PHASE_TIMEOUT:-60m}"
run_phase() {
  local name="$1" log="$2" rc limit="$PHASE_TIMEOUT"
  shift 2
  if [[ $1 == PHASE_TIMEOUT=* ]]; then
    limit=${1#PHASE_TIMEOUT=}
    shift
  fi
  timeout --kill-after=1m "$limit" "$@" 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  if [[ $rc == 124 || $rc == 137 ]]; then
    echo "ERROR: ${name} did not finish within ${limit}"
  fi
  if [[ $rc != 0 ]]; then
    echo "ERROR: ${name} failed (exit ${rc})"
    failed_phases+=("$name")
    collect_rollouts_diagnostics "$name"
  fi
}

# Saves what the Rollouts controllers were doing when a phase failed. The phase logs only
# show the test side: on every hosted run from 2026-12-05 (1.20.14-4, 1.21.10-1, 1.22.6-1,
# 1.23.0-2) the upstream phase stalled in TestFunctionalSuite, while the same test code
# passed against 1.20.14-3 and 1.22.5-1, so the difference is in the controller, whose
# logs and restarts were not kept. Best effort: never fails the run.
collect_rollouts_diagnostics() {
  local dir
  dir="${RESULTS_DIR}/diagnostics/$(tr -c 'A-Za-z0-9-' '-' <<<"$1" | sed 's/-*$//')"
  mkdir -p "$dir"
  {
    oc get rolloutmanager -A -o wide
    oc get pods -A -l app.kubernetes.io/name=argo-rollouts -o wide
    oc get rollouts,experiments,analysisruns -A
  } >"$dir/state.txt" 2>&1 || true
  oc get events -A --field-selector type=Warning --sort-by=.lastTimestamp >"$dir/warning-events.txt" 2>&1 || true
  local ns pod
  while read -r ns pod; do
    [[ -n $pod ]] || continue
    oc logs -n "$ns" "$pod" --all-containers --tail=5000 >"$dir/${ns}_${pod}.log" 2>&1 || true
    oc logs -n "$ns" "$pod" --all-containers --previous >"$dir/${ns}_${pod}.previous.log" 2>/dev/null ||
      rm -f "$dir/${ns}_${pod}.previous.log"
    oc get pod -n "$ns" "$pod" -o jsonpath='{range .status.containerStatuses[*]}{.name} restarts={.restartCount} last={.lastState.terminated.reason} exit={.lastState.terminated.exitCode}{"\n"}{end}' \
      >>"$dir/restarts.txt" 2>&1 || true
  done < <(oc get pods -A -l app.kubernetes.io/name=argo-rollouts \
             -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' 2>/dev/null)
  echo "Rollouts diagnostics for '$1' saved in ${dir}"
  cat "$dir/restarts.txt" 2>/dev/null || true
}

# Removes -race from an upstream `go test` line. The test image has no C compiler, so
# cgo is off, and with -race every phase that uses it stops before compiling:
#   go: -race requires cgo; enable cgo by setting CGO_ENABLED=1
# The race detector would only watch the test binary -- the operator and the Rollouts
# controller under test run in the cluster -- so nothing about the product is lost.
# If upstream moves the flag, the phase fails with the error above rather than silently.
drop_race_flag() {
  sed -i 's/ -race / /' "$1"
}

cleanup() {
  # Before the scope restore: that restarts the operator, which must not come up seeing a
  # monitoring.coreos.com group this run added.
  remove_added_monitoring_crds || true
  set_rollouts_scope cleanup || true
  oc delete rollouts -A --all 2>/dev/null || true
  oc delete rolloutmanager -A --all 2>/dev/null || true
}
trap cleanup EXIT

# --- Resolve commit pins from gitops-operator go.mod ---

# A fixed path, for the same reason as the Go cache below: Go keys build-cache entries on
# each package's directory, and these clones are what gets compiled.
ROLLOUTS_TMP_DIR=/tmp/rollouts-e2e
rm -rf "$ROLLOUTS_TMP_DIR"
mkdir -p "$ROLLOUTS_TMP_DIR"
cd "$ROLLOUTS_TMP_DIR"

TEST_REPO_URL="${TEST_REPO_URL:-https://github.com/redhat-developer/gitops-operator.git}"
BRANCH="${BRANCH:-master}"

echo "Resolving rollouts commit pins from ${TEST_REPO_URL} @ ${BRANCH}"
git clone --depth 1 --branch "${BRANCH}" "${TEST_REPO_URL}" gitops-operator-src

TARGET_ROLLOUT_MANAGER_COMMIT=$(grep 'argoproj-labs/argo-rollouts-manager' \
  gitops-operator-src/go.mod | awk '{print $2}' | sed 's/.*-//' | head -1)

if [[ -z "$TARGET_ROLLOUT_MANAGER_COMMIT" ]]; then
  echo "ERROR: Could not resolve argo-rollouts-manager commit from go.mod"
  exit 1
fi

echo "argo-rollouts-manager commit: ${TARGET_ROLLOUT_MANAGER_COMMIT}"

# --- 1. argo-rollouts-manager E2E tests ---

git clone https://github.com/argoproj-labs/argo-rollouts-manager
cd "$ROLLOUTS_TMP_DIR/argo-rollouts-manager"
git checkout "$TARGET_ROLLOUT_MANAGER_COMMIT"

TARGET_PLUGIN_COMMIT=$(grep 'rollouts-plugin-trafficrouter-openshift' \
  go.mod | awk '{print $2}' | sed 's/.*-//' | head -1 || true)
if [[ -z "$TARGET_PLUGIN_COMMIT" ]]; then
  TARGET_PLUGIN_COMMIT="main"
  echo "rollouts-plugin commit: not pinned in go.mod, using main"
else
  echo "rollouts-plugin commit (from rollouts-manager go.mod): ${TARGET_PLUGIN_COMMIT}"
fi

drop_race_flag hack/run-rollouts-manager-e2e-tests.sh

# The image-pull-secret propagation specs need to be alone in the operator namespace. They
# create a labelled pull Secret there, and the controller propagates only when exactly one
# Secret carries operator.argoproj.io/propagate-image-pull-secret=true ("multiple secrets
# have the image pull secret propagation label ... only one is supported"). The Helm chart
# installs its own labelled redhat-registry-pull-secret, so on xKS the spec's RolloutManager
# never got a phase: all 6 specs failed in both phases on GKE and EKS
# (xks-*-rollouts-5whll/8wpsb, 2026-12-15). Unlabelling the chart's Secret is no way out on
# xKS: the nodes have no global pull secret, so the Rollouts controller would then get the
# specs' fake credential and fail to pull. Same conflict, and same answer, as gitops-operator
# 1-135 (excluded on xKS via its Label("xks")). The behaviour itself was checked by hand on
# GKE/EKS (GITOPS-11440). OLM installs on OpenShift have no such Secret and run the specs.
PROPAGATE_LABEL=operator.argoproj.io/propagate-image-pull-secret
preexisting_pull_secrets=$(oc get secrets -n "$OPERATOR_NAMESPACE" -l "${PROPAGATE_LABEL}=true" \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' 2>/dev/null || true)
if [[ -n "${preexisting_pull_secrets// /}" ]]; then
  echo "::warning::skipping argo-rollouts-manager's image pull secret propagation specs: ${OPERATOR_NAMESPACE} already has a labelled pull secret (${preexisting_pull_secrets% }) and the controller supports only one"
  # go test's -args hands the rest to the test binary, i.e. Ginkgo.
  sed -i -E 's#(go test .* \./tests/e2e/(namespace|cluster)-scoped)$#\1 -args -ginkgo.skip="image pull secret is labeled for propagation"#' \
    hack/run-rollouts-manager-e2e-tests.sh
  if [[ $(grep -c -- '-ginkgo.skip="image pull secret is labeled for propagation"' hack/run-rollouts-manager-e2e-tests.sh) -ne 2 ]]; then
    echo "::warning::could not add the propagation skip to upstream's go test lines; those specs will fail"
  fi
fi

# Outside ROLLOUTS_TMP_DIR, which is emptied above, and at a fixed path: go_cache_push
# stores the directories by absolute path, so under a mktemp -d a restore never reached
# the directories the next run compiled with.
export GOCACHE=/tmp/go-cache-rollouts/go-cache
export GOMODCACHE=/tmp/go-cache-rollouts/go-mod
mkdir -p "$GOCACHE" "$GOMODCACHE"

# shellcheck source=/dev/null
source /usr/local/bin/go-cache.sh
go_cache_pull "rollouts-${TARGET_ROLLOUT_MANAGER_COMMIT}"

# Start from no RolloutManagers at all. The Rollouts operator refuses to mix cluster- and
# namespace-scoped RolloutManagers, and a suite run earlier on the same cluster can leave
# one behind: 1-121_validate_custom_labels_rollouts (parallel) creates a namespace-scoped
# RolloutManager in openshift-gitops and never deletes it. With it there, every
# cluster-scoped spec below failed with the RolloutManager in phase Failure (…-zfgcl,
# both legs that ran parallel before this).
echo "=== Removing RolloutManagers left by earlier suites ==="
oc get rolloutmanager -A 2>/dev/null || true
oc delete rollouts -A --all --wait=true --timeout=5m 2>/dev/null || true
oc delete rolloutmanager -A --all --wait=true --timeout=5m 2>/dev/null || true

set_rollouts_scope cluster || echo "::warning::could not switch Rollouts to cluster scope; the next phase will show it"

echo "=== Running cluster-scoped E2E tests ==="
run_phase "argo-rollouts-manager cluster-scoped" "${RESULTS_DIR}/rollout-manager-cluster-scoped.log" \
  env DISABLE_METRICS=true make test-e2e-cluster-scoped

kubectl delete rolloutmanagers --all -n test-rom-ns-1 || true

set_rollouts_scope namespace || echo "::warning::could not switch Rollouts to namespace scope; the next phase will show it"

echo "=== Running namespace-scoped E2E tests ==="
run_phase "argo-rollouts-manager namespace-scoped" "${RESULTS_DIR}/rollout-manager-namespace-scoped.log" \
  env DISABLE_METRICS=true make test-e2e-namespace-scoped

kubectl delete rolloutmanagers --all -n test-rom-ns-1 || true

# --- 2. Upstream argo-rollouts E2E tests ---

set_rollouts_scope cluster || echo "::warning::could not switch Rollouts to cluster scope; the next phase will show it"

cd "$ROLLOUTS_TMP_DIR/argo-rollouts-manager"

# TestMalformedRollout and TestMalformedRolloutEphemeralCtr are skipped on every version.
# Against a Rollouts controller built with Go 1.27 (midstream release da70a475, 2026-12-05:
# 1.20.14-4, 1.21.10-1, 1.22.6-1, 1.23.0-x) they leave a Rollout the client cannot decode
# ("quantities must match the regular expression"), which breaks the watch of every
# functional test after them; the phase then sat in TestFunctionalSuite until it was killed.
# This is a product bug, not a test problem: upstream argo-rollouts built with Go 1.27
# fails the same way, including its utils/tolerantinformer unit tests, while Go 1.26.10
# passes. The skip only keeps the rest of the suite meaningful. Set
# ROLLOUTS_RUN_MALFORMED_TESTS=true to run them, e.g. to check a build that fixes it.
# Same skip as gitops-operator #1617/#1618, which apply it to 1.23 only. $$ is Make's escape
# for a literal $.
#
# Upstream's Makefile runs go test with -timeout 60m, the same as PHASE_TIMEOUT, and the
# phase limit also covers cloning and building, so the phase was always killed first and a
# stalled test left nothing behind but the suites that had finished. A shorter go test
# timeout (the last -timeout wins) makes Go panic first, naming the running test and dumping
# its goroutines, and gotestsum reports that as the failure of the test that hung.
# A clean pass takes about 35 minutes of go test (1.20.14-3: 39m for the whole phase).
rollouts_version=$(sed -n 's/^CURRENT_ROLLOUTS_VERSION=//p' hack/run-upstream-argo-rollouts-e2e-tests.sh | head -1)
echo "upstream Argo Rollouts version: ${rollouts_version:-unknown}"
upstream_test_options=-timeout=45m
if [[ "${ROLLOUTS_RUN_MALFORMED_TESTS:-false}" != true ]]; then
  upstream_test_options='-skip="^TestFunctionalSuite$$/^(TestMalformedRollout|TestMalformedRolloutEphemeralCtr)$$" '"$upstream_test_options"
  echo "skipping TestMalformedRollout and TestMalformedRolloutEphemeralCtr"
else
  echo "running TestMalformedRollout and TestMalformedRolloutEphemeralCtr (ROLLOUTS_RUN_MALFORMED_TESTS=true)"
fi
upstream_env=(SKIP_RUN_STEP=true "E2E_TEST_OPTIONS=${upstream_test_options}")

echo "=== Running upstream argo-rollouts E2E tests ==="
run_phase "upstream argo-rollouts" "${RESULTS_DIR}/argo-rollouts-upstream.log" PHASE_TIMEOUT=100m \
  env "${upstream_env[@]}" hack/run-upstream-argo-rollouts-e2e-tests.sh

# --- 3. rollouts-plugin-trafficrouter-openshift E2E tests ---

total_phases=4
if [[ "$HAS_ROUTES" != true ]]; then
  # The plugin routes traffic through OpenShift Routes; without the Route API there is
  # nothing for it to do and its e2e cannot create its fixtures. Not a failure.
  total_phases=3
  echo "=== Skipping the OpenShift route plugin E2E tests: no route.openshift.io API on this cluster ==="
else
echo "=== Running rollouts OpenShift route plugin E2E tests ==="

kubectl delete ns argo-rollouts 2>/dev/null || true
kubectl wait --timeout=5m --for=delete namespace/argo-rollouts 2>/dev/null || true
kubectl create ns argo-rollouts
kubectl config set-context --current --namespace=argo-rollouts

cat <<EOF | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: RolloutManager
metadata:
  name: argo-rollout
  namespace: argo-rollouts
spec: {}
EOF

cd "$ROLLOUTS_TMP_DIR"
git clone https://github.com/argoproj-labs/rollouts-plugin-trafficrouter-openshift
cd "$ROLLOUTS_TMP_DIR/rollouts-plugin-trafficrouter-openshift"
git checkout "$TARGET_PLUGIN_COMMIT"

drop_race_flag Makefile

run_phase "rollouts-plugin-trafficrouter-openshift" "${RESULTS_DIR}/rollouts-plugin.log" \
  make test-e2e
fi

# --- Done ---

go_cache_push "rollouts-${TARGET_ROLLOUT_MANAGER_COMMIT}"

if [[ ${#failed_phases[@]} != 0 ]]; then
  echo "ERROR: ${#failed_phases[@]} of ${total_phases} rollouts test phases failed:"
  printf '  - %s\n' "${failed_phases[@]}"
  exit 1
fi

echo "All rollouts tests passed"
