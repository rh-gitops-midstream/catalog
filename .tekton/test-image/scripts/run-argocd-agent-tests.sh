#!/usr/bin/env bash
# Argo CD agent tests for OpenShift GitOps, across two clusters (or one).
#
# MODE=smoke (default): a quick end-to-end check, described below.
# MODE=thorough: the same setup with upstream's names, then the argocd-agent project's own
#   e2e suites (github.com/argoproj-labs/argocd-agent, test/e2e) run against it. See
#   "Thorough mode" further down.
#
# Sets up an Argo CD agent principal on one cluster and a managed and an autonomous agent on
# another, the way the operator's own e2e test 1-053 does, but with plain shell and kubectl
# so it runs on any Kubernetes the operator supports (EKS, GKE, AKS, OpenShift):
#
#   principal cluster                         agent cluster
#   ns  <prefix>-principal                    ns  <prefix>-managed-agent
#       ArgoCD "argocd-hub": principal on,        ArgoCD "argocd-spoke": agent, mode managed
#         app controller off, Service LB      ns  <prefix>-autonomous-agent
#   ns  <prefix>-managed     (hub-side apps)      ArgoCD "argocd-spoke": agent, mode autonomous
#   ns  <prefix>-autonomous  (hub-side apps)  ns  <prefix>-app-managed / -app-autonomous
#                                                 (where the guestbook app is deployed)
#
# and checks, in order:
#   1. the principal and both agents start, and the principal reports both agents connected
#   2. managed mode: an Application created on the principal syncs to the agent cluster and
#      reports Synced/Healthy back on the principal
#   3. autonomous mode: an Application created on the agent cluster becomes Synced/Healthy
#      there and shows up, Synced/Healthy, on the principal
#
# Certificates (CA, principal and resource-proxy server certs, agent client certs) and the
# JWT signing key are generated with openssl for this run only, in a private temp directory
# that is removed on exit. Everything the script creates is removed on exit unless KEEP=true,
# and the operator setting it changes (ARGOCD_CLUSTER_CONFIG_NAMESPACES) is restored.
#
# Environment:
#   PRINCIPAL_KUBECONFIG   kubeconfig of the principal cluster (default: $KUBECONFIG)
#   PRINCIPAL_CONTEXT      context in it (default: its current context)
#   AGENT_KUBECONFIG       kubeconfig of the agent cluster (default: PRINCIPAL_KUBECONFIG)
#   AGENT_CONTEXT          context in it (default: its current context)
#   AUTONOMOUS_KUBECONFIG  kubeconfig of the cluster for the autonomous agent (default:
#                          AGENT_KUBECONFIG). Upstream's thorough suites assume the managed and
#                          autonomous agents are on different clusters.
#   AUTONOMOUS_CONTEXT     context in it (default: AGENT_CONTEXT)
#   AGENT_SMOKE_CONFIRM    must equal "<principal API server>,<agent API server>"; the
#                          script prints the value to use and refuses to run without it
#   PRINCIPAL_SERVICE_TYPE LoadBalancer (default when the clusters differ) or ClusterIP
#                          (default when they are the same cluster)
#   PRINCIPAL_ADDRESS      address agents dial, overriding the LoadBalancer one (e.g. a DNS
#                          name you point at it); added to the principal certificate
#   NAME_PREFIX            prefix for namespaces (default agent-smoke)
#   OPERATOR_NAMESPACE     where the operator runs (default: found automatically)
#   APP_REPO / APP_PATH    app to deploy (default argoproj/argocd-example-apps guestbook)
#   TIMEOUT                seconds to wait for each condition (default 300)
#   KEEP=true              leave everything in place for debugging (no cleanup)
#
# Thorough mode (MODE=thorough):
#   Deploys with the names upstream's fixture hardcodes: ArgoCD instances named "argocd" in
#   argocd-principal (principal cluster), argocd-managed and argocd-autonomous (agent cluster),
#   agents named agent-managed and agent-autonomous. Adds what upstream's dev environment
#   configures (permissive default AppProjects, exec enabled, admin RBAC, the
#   argocd-initial-admin-secret and argocd-redis secrets under upstream's names), writes a
#   kubeconfig with the vcluster-control-plane / vcluster-agent-managed /
#   vcluster-agent-autonomous contexts the fixture looks for, port-forwards the principal's
#   argocd-server and both Redis instances to localhost, clones argocd-agent at
#   AGENT_E2E_REF, adds env overrides for those addresses to its fixture, and runs
#   go test with ARGOCD_AGENT_IN_CLUSTER=true (tests that need to stop/start local
#   processes skip themselves). Suites that need fault injection (resync), SPIFFE, TLS hot
#   reload, self-registration or destination-based mapping are not in the default list.
#   AGENT_E2E_REF          argocd-agent tag/commit matching the agent the build ships
#                          (default v0.11.1, GitOps 1.23)
#   AGENT_E2E_TESTS        space-separated test functions to run (default: the curated list)
#   AGENT_E2E_SKIP         go test -skip pattern (default: the tests that edit argocd-cm; set
#                          to empty to run them anyway)
#   AGENT_E2E_TIMEOUT      go test -timeout (default 90m)
#   RESULTS_DIR            where the go test log is kept (default /tmp/argocd-agent-e2e-results)
#   Needs also: git, go (GOTOOLCHAIN=auto fetches the version upstream needs).
#   Note: upstream's tests also create namespaces such as guestbook on the agent cluster;
#   those are not removed.
#
# Requires: bash, kubectl, OpenSSL 1.1.1+ (not macOS LibreSSL: brew install openssl@3), jq,
# base64. Exit code 0 means every check passed.

set -uo pipefail

PRINCIPAL_KUBECONFIG="${PRINCIPAL_KUBECONFIG:-${KUBECONFIG:-$HOME/.kube/config}}"
AGENT_KUBECONFIG="${AGENT_KUBECONFIG:-$PRINCIPAL_KUBECONFIG}"
PRINCIPAL_CONTEXT="${PRINCIPAL_CONTEXT:-}"
AGENT_CONTEXT="${AGENT_CONTEXT:-}"
AUTONOMOUS_KUBECONFIG="${AUTONOMOUS_KUBECONFIG:-$AGENT_KUBECONFIG}"
AUTONOMOUS_CONTEXT="${AUTONOMOUS_CONTEXT:-$AGENT_CONTEXT}"
NAME_PREFIX="${NAME_PREFIX:-agent-smoke}"
APP_REPO="${APP_REPO:-https://github.com/argoproj/argocd-example-apps}"
APP_PATH="${APP_PATH:-guestbook}"
TIMEOUT="${TIMEOUT:-300}"
KEEP="${KEEP:-false}"

MODE="${MODE:-smoke}"
case "$MODE" in smoke|thorough) ;; *) echo "ERROR: MODE must be smoke or thorough" >&2; exit 2 ;; esac
AGENT_E2E_REF="${AGENT_E2E_REF:-v0.11.1}"
AGENT_E2E_TIMEOUT="${AGENT_E2E_TIMEOUT:-90m}"
RESULTS_DIR="${RESULTS_DIR:-/tmp/argocd-agent-e2e-results}"
# Upstream suites that work against operator-managed components (see "Thorough mode").
# Not TestGPGKeyTestSuite: it assumes argocd-gpg-keys-cm belongs to the test, while the
# operator owns that ConfigMap on every instance and recreates it as soon as it is deleted.
AGENT_E2E_TESTS="${AGENT_E2E_TESTS:-TestBasicTestSuite TestApplicationSuite TestAppProjectTestSuite \
TestSyncTestSuite TestDeleteTestSuite TestRepositoryTestSuite TestRepoCredsTestSuite \
TestSkipSyncTestSuite TestResourceTrackingTestSuite TestRecreateActionTestSuite TestLogsStreamingTestSuite \
TestRedisProxyTestSuite TestResourceProxyTestSuite TestTerminalStreamingTestSuite TestAdoptionTestSuite \
TestBlocklistTestSuite TestCacheTestSuite TestClusterTestSuite TestHTTP1DowngradeTestSuite}"
# Individual tests (go test -skip) that change Argo CD settings by editing argocd-cm directly:
# the operator owns argocd-cm and reverts such edits within seconds (checked 12-16 on a Helm
# install), so they can only pass against a plain Argo CD. With the operator these settings go
# through the ArgoCD CR (spec.resourceTrackingMethod, resource action customizations).
#   Test_ResourceTracking_Label, Test_ResourceTracking_AnnotationAndLabel: set
#     application.resourceTrackingMethod on the managed agent
#   Test_ResourceProxy_ResourceActions: adds resource.customizations.actions.apps_Deployment
#     on the principal
AGENT_E2E_SKIP="${AGENT_E2E_SKIP-/(Test_ResourceTracking_Label|Test_ResourceTracking_AnnotationAndLabel|Test_ResourceProxy_ResourceActions)\$}"

if [[ "$MODE" == thorough ]]; then
  # The names upstream's e2e fixture hardcodes (test/e2e/fixture).
  HUB=argocd; SPOKE=argocd
  NS_PRINCIPAL="argocd-principal"
  AGENT_MANAGED="agent-managed"; AGENT_AUTONOMOUS="agent-autonomous"
  NS_MANAGED_AGENT="argocd-managed"; NS_AUTONOMOUS_AGENT="argocd-autonomous"
else
  HUB=argocd-hub          # principal ArgoCD instance name
  SPOKE=argocd-spoke      # agent ArgoCD instance name (one per agent namespace)
  NS_PRINCIPAL="${NAME_PREFIX}-principal"
  AGENT_MANAGED="${NAME_PREFIX}-managed"          # agent name = its namespace on the hub
  AGENT_AUTONOMOUS="${NAME_PREFIX}-autonomous"
  NS_MANAGED_AGENT="${NAME_PREFIX}-managed-agent"
  NS_AUTONOMOUS_AGENT="${NAME_PREFIX}-autonomous-agent"
fi
NS_APP_MANAGED="${NAME_PREFIX}-app-managed"
NS_APP_AUTONOMOUS="${NAME_PREFIX}-app-autonomous"
PROJECT="agent-smoke-project"
PRINCIPAL_DEPLOY="${HUB}-agent-principal"
AGENT_DEPLOY="${SPOKE}-agent-agent"
RESOURCE_PROXY_SVC="${HUB}-agent-principal-resource-proxy"

P() { kubectl --kubeconfig "$PRINCIPAL_KUBECONFIG" ${PRINCIPAL_CONTEXT:+--context "$PRINCIPAL_CONTEXT"} "$@"; }
A() { kubectl --kubeconfig "$AGENT_KUBECONFIG" ${AGENT_CONTEXT:+--context "$AGENT_CONTEXT"} "$@"; }
# The autonomous agent's cluster; the same as A unless AUTONOMOUS_KUBECONFIG/_CONTEXT say otherwise.
U() { kubectl --kubeconfig "$AUTONOMOUS_KUBECONFIG" ${AUTONOMOUS_CONTEXT:+--context "$AUTONOMOUS_CONTEXT"} "$@"; }

PASSED=() FAILED=()
step() { echo; echo "=== $*"; }
pass() { echo "PASS: $*"; PASSED+=("$*"); }
fail() { echo "FAIL: $*"; FAILED+=("$*"); }
die()  { echo "ERROR: $*" >&2; exit 2; }

# deploy_ready <side> <deployment> <namespace>
deploy_ready() { [[ "$($1 get deploy "$2" -n "$3" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; }
# side_name P|A|U -> principal|agent|autonomous agent
side_name() { case $1 in P) echo principal ;; A) echo agent ;; U) echo "autonomous agent" ;; esac; }
# get/set per-side values without associative arrays (macOS ships bash 3.2)
sv() { local n="$1_$2"; printf '%s' "${!n:-}"; }
setsv() { printf -v "$1_$2" '%s' "$3"; }

# wait_for <description> <command...>: retries the command every 5s until TIMEOUT.
wait_for() {
  local what="$1" deadline=$((SECONDS + TIMEOUT)); shift
  until "$@" >/dev/null 2>&1; do
    (( SECONDS < deadline )) || { echo "  timed out after ${TIMEOUT}s waiting for: $what"; return 1; }
    sleep 5
  done
}

for tool in kubectl openssl jq base64; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is required"
done

# --------------------------------------------------------------- preflight -------
server_of() { kubectl --kubeconfig "$1" ${2:+--context "$2"} config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null; }
P_SERVER=$(server_of "$PRINCIPAL_KUBECONFIG" "$PRINCIPAL_CONTEXT")
A_SERVER=$(server_of "$AGENT_KUBECONFIG" "$AGENT_CONTEXT")
U_SERVER=$(server_of "$AUTONOMOUS_KUBECONFIG" "$AUTONOMOUS_CONTEXT")
[[ -n "$P_SERVER" && -n "$A_SERVER" && -n "$U_SERVER" ]] || die "could not read the API server of every cluster (check the kubeconfigs and contexts)"
# Everything on one cluster: the agents can reach the principal through a ClusterIP.
SAME_CLUSTER=false; [[ "$P_SERVER" == "$A_SERVER" && "$P_SERVER" == "$U_SERVER" ]] && SAME_CLUSTER=true
# One representative side per distinct cluster, for per-cluster work (operator setting, checks).
SIDES=(P); [[ "$A_SERVER" != "$P_SERVER" ]] && SIDES+=(A)
[[ "$U_SERVER" != "$P_SERVER" && "$U_SERVER" != "$A_SERVER" ]] && SIDES+=(U)
server_of_side() { case $1 in P) echo "$P_SERVER" ;; A) echo "$A_SERVER" ;; U) echo "$U_SERVER" ;; esac; }
CONFIRM="${P_SERVER},${A_SERVER}"; [[ "$U_SERVER" != "$A_SERVER" ]] && CONFIRM+=",${U_SERVER}"
PRINCIPAL_SERVICE_TYPE="${PRINCIPAL_SERVICE_TYPE:-$([[ $SAME_CLUSTER == true ]] && echo ClusterIP || echo LoadBalancer)}"

echo "principal cluster: $P_SERVER"
echo "agent cluster:     $A_SERVER$([[ $SAME_CLUSTER == true ]] && echo "  (same cluster)")"
[[ "$U_SERVER" != "$A_SERVER" ]] && echo "autonomous agent:  $U_SERVER"
echo "principal Service: $PRINCIPAL_SERVICE_TYPE"
if [[ "${AGENT_SMOKE_CONFIRM:-}" != "$CONFIRM" ]]; then
  echo
  echo "This creates and later deletes namespaces ${NAME_PREFIX}-* and Argo CD instances on those"
  echo "clusters, changes the GitOps operator's ARGOCD_CLUSTER_CONFIG_NAMESPACES while it runs,"
  [[ "$PRINCIPAL_SERVICE_TYPE" == LoadBalancer ]] && echo "and creates a cloud load balancer for the principal (billable while it exists)."
  echo "To go ahead, run again with:"
  echo "  AGENT_SMOKE_CONFIRM='${CONFIRM}' $0"
  exit 1
fi
if [[ $SAME_CLUSTER == false && "$PRINCIPAL_SERVICE_TYPE" == ClusterIP && -z "${PRINCIPAL_ADDRESS:-}" ]]; then
  die "PRINCIPAL_SERVICE_TYPE=ClusterIP across clusters needs PRINCIPAL_ADDRESS (agents cannot reach a ClusterIP)"
fi

for side in "${SIDES[@]}"; do
  $side auth can-i '*' '*' --all-namespaces >/dev/null 2>&1 || die "not cluster-admin on the $(side_name $side) cluster"
  $side get crd argocds.argoproj.io >/dev/null 2>&1 || die "no ArgoCD CRD on the $(side_name $side) cluster: is the GitOps operator installed?"
done

# ------------------------------------------- operator: cluster-scoped instances -------
# The principal and agent ArgoCD instances must be cluster-scoped, which the operator allows
# only for namespaces listed in ARGOCD_CLUSTER_CONFIG_NAMESPACES. OLM installs take it on the
# Subscription (OLM copies it to the Deployment); Helm installs (xKS) on the Deployment itself.
OPERATOR_DEPLOY=openshift-gitops-operator-controller-manager
find_operator_ns() {
  local side=$1
  if [[ -n "${OPERATOR_NAMESPACE:-}" ]]; then echo "$OPERATOR_NAMESPACE"; return; fi
  $side get deploy -A -o jsonpath="{range .items[?(@.metadata.name=='${OPERATOR_DEPLOY}')]}{.metadata.namespace}{\"\n\"}{end}" 2>/dev/null | head -1
}
for side in "${SIDES[@]}"; do
  ns=$(find_operator_ns $side)
  [[ -n "$ns" ]] || die "no ${OPERATOR_DEPLOY} found on the $(side_name $side) cluster"
  setsv OP_NS $side "$ns"
  sub=$($side get subscription -n "$ns" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  if [[ -n "$sub" ]]; then
    setsv OP_MODE $side olm; setsv OP_SUB $side "$sub"
    # What the Subscription itself carried (usually nothing: the CSV supplies the default).
    setsv ORIG_SUB_CCN $side "$($side get subscription "$sub" -n "$ns" -o json |
      jq -r '[.spec.config.env[]? | select(.name=="ARGOCD_CLUSTER_CONFIG_NAMESPACES") | .value][0] // ""')"
  else
    setsv OP_MODE $side deployment
  fi
  setsv ORIG_CCN $side "$($side get deploy "$OPERATOR_DEPLOY" -n "$ns" -o json |
    jq -r '[.spec.template.spec.containers[0].env[]? | select(.name=="ARGOCD_CLUSTER_CONFIG_NAMESPACES") | .value][0] // ""')"
  echo "operator on $(side_name $side) cluster: ${ns} ($(sv OP_MODE $side)), ARGOCD_CLUSTER_CONFIG_NAMESPACES='$(sv ORIG_CCN $side)'"
done

# set_ccn <side> <value>: sets ARGOCD_CLUSTER_CONFIG_NAMESPACES, keeping every other env entry.
set_ccn() {
  local side=$1 value=$2 ns
  ns=$(sv OP_NS "$1")
  if [[ $(sv OP_MODE "$side") == olm ]]; then
    local patch
    patch=$($side get subscription "$(sv OP_SUB "$side")" -n "$ns" -o json | jq -c --arg v "$value" '
      ((.spec.config.env // []) | map(select(.name != "ARGOCD_CLUSTER_CONFIG_NAMESPACES"))
        + (if $v == "" then [] else [{name: "ARGOCD_CLUSTER_CONFIG_NAMESPACES", value: $v}] end)) as $env
      | {spec: {config: {env: (if $env == [] then null else $env end)}}}')
    $side patch subscription "$(sv OP_SUB "$side")" -n "$ns" --type merge -p "$patch" >/dev/null
  else
    local patch
    patch=$($side get deploy "$OPERATOR_DEPLOY" -n "$ns" -o json | jq -c --arg v "$value" '
      .metadata.resourceVersion as $rv
      | (((.spec.template.spec.containers[0].env // []) | map(select(.name != "ARGOCD_CLUSTER_CONFIG_NAMESPACES")))
         + (if $v == "" then [] else [{name: "ARGOCD_CLUSTER_CONFIG_NAMESPACES", value: $v}] end)) as $env
      | [{op: "test", path: "/metadata/resourceVersion", value: $rv},
         {op: "add", path: "/spec/template/spec/containers/0/env", value: $env}]')
    $side patch deploy "$OPERATOR_DEPLOY" -n "$ns" --type json -p "$patch" >/dev/null
  fi
}
ccn_is() {
  local side=$1 want=$2
  [[ "$($side get deploy "$OPERATOR_DEPLOY" -n "$(sv OP_NS "$side")" -o json |
        jq -r '[.spec.template.spec.containers[0].env[]? | select(.name=="ARGOCD_CLUSTER_CONFIG_NAMESPACES") | .value][0] // ""')" == "$want" ]]
}
wait_operator() {
  local side=$1 want=$2
  wait_for "operator env ARGOCD_CLUSTER_CONFIG_NAMESPACES='$want'" ccn_is "$side" "$want" || return 1
  $side rollout status deploy "$OPERATOR_DEPLOY" -n "$(sv OP_NS "$side")" --timeout="${TIMEOUT}s" >/dev/null
}
join_ns() { local out; out=$(printf '%s\n' "$@" | sed 's/^ *//;s/ *$//' | awk 'NF && !seen[$0]++'); printf '%s' "${out//$'\n'/, }"; }

# --------------------------------------------------------------- cleanup -------
WORK=$(mktemp -d); chmod 700 "$WORK"
CHANGED_CCN=()
PF_PIDS=()
cleanup() {
  local rc=$? pid
  for pid in "${PF_PIDS[@]+"${PF_PIDS[@]}"}"; do pkill -P "$pid" 2>/dev/null; kill "$pid" 2>/dev/null; done
  rm -rf "$WORK"
  if [[ "$KEEP" == true ]]; then
    echo; echo "KEEP=true: leaving the test resources and operator setting in place"
    return $rc
  fi
  echo; echo "=== Cleanup"
  A delete argocd "$SPOKE" -n "$NS_MANAGED_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  U delete argocd "$SPOKE" -n "$NS_AUTONOMOUS_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete argocd "$HUB" -n "$NS_PRINCIPAL" --ignore-not-found --wait=false >/dev/null 2>&1
  sleep 10
  A delete applications.argoproj.io --all -n "$NS_MANAGED_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  U delete applications.argoproj.io --all -n "$NS_AUTONOMOUS_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete applications.argoproj.io --all -n "$AGENT_MANAGED" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete applications.argoproj.io --all -n "$AGENT_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete ns "$NS_MANAGED_AGENT" "$NS_APP_MANAGED" --ignore-not-found --wait=false >/dev/null 2>&1
  U delete ns "$NS_AUTONOMOUS_AGENT" "$NS_APP_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete ns "$NS_PRINCIPAL" "$AGENT_MANAGED" "$AGENT_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete clusterrolebinding "${NS_MANAGED_AGENT}-admin" "${NS_MANAGED_AGENT}-agent-admin" --ignore-not-found >/dev/null 2>&1
  U delete clusterrolebinding "${NS_AUTONOMOUS_AGENT}-admin" "${NS_AUTONOMOUS_AGENT}-agent-admin" --ignore-not-found >/dev/null 2>&1
  P delete clusterrolebinding "${NS_PRINCIPAL}-server-exec" --ignore-not-found >/dev/null 2>&1
  P delete clusterrole "${NS_PRINCIPAL}-server-exec" --ignore-not-found >/dev/null 2>&1
  local side
  for side in "${CHANGED_CCN[@]+"${CHANGED_CCN[@]}"}"; do
    local orig
    if [[ $(sv OP_MODE "$side") == olm ]]; then orig=$(sv ORIG_SUB_CCN "$side"); else orig=$(sv ORIG_CCN "$side"); fi
    set_ccn "$side" "$orig" && echo "restored ARGOCD_CLUSTER_CONFIG_NAMESPACES on the $(side_name "$side") cluster (${orig:-removed our override})"
  done
  echo "namespaces are deleting in the background"
  return $rc
}
trap cleanup EXIT

# ------------------------------------------------------------ namespaces -------
step "Namespaces"
for ns in "$NS_PRINCIPAL" "$AGENT_MANAGED" "$AGENT_AUTONOMOUS"; do
  P create ns "$ns" --dry-run=client -o yaml | P apply -f - >/dev/null
done
A create ns "$NS_MANAGED_AGENT" --dry-run=client -o yaml | A apply -f - >/dev/null
U create ns "$NS_AUTONOMOUS_AGENT" --dry-run=client -o yaml | U apply -f - >/dev/null
if [[ "$MODE" == smoke ]]; then
  for pair in "A $NS_APP_MANAGED" "U $NS_APP_AUTONOMOUS"; do
    side=${pair%% *}; ns=${pair#* }
    $side create ns "$ns" --dry-run=client -o yaml | $side apply -f - >/dev/null
    $side label ns "$ns" argocd.argoproj.io/managed-by-cluster-argocd="$SPOKE" --overwrite >/dev/null
  done
fi
# As in 1-053: the gitops-operator narrows the application controller's cluster role, so
# the agents' controllers get admin to deploy the app. Thorough mode gives cluster-admin, as
# upstream's dev environment does: its suites create namespaces and cluster-scoped objects.
AGENT_CONTROLLER_ROLE="admin"; [[ "$MODE" == thorough ]] && AGENT_CONTROLLER_ROLE="cluster-admin"
# The agent itself reads live resources for the principal's resource proxy (resource view,
# actions, logs, terminal in the principal's UI); the operator does not grant it that, and
# gitops-operator's own 1-059 binds the agent's ServiceAccount to admin for the same reason.
# Without it every resource-proxy request is refused on the agent ("argocd-agent-agent cannot
# get deployments ..."), which failed upstream's ResourceProxy, Logs and Terminal suites (12-16).
for pair in "A $NS_MANAGED_AGENT" "U $NS_AUTONOMOUS_AGENT"; do
  side=${pair%% *}; ns=${pair#* }
  $side create clusterrolebinding "${ns}-admin" --clusterrole="$AGENT_CONTROLLER_ROLE" \
    --serviceaccount="${ns}:${SPOKE}-argocd-application-controller" --dry-run=client -o yaml | $side apply -f - >/dev/null
  $side create clusterrolebinding "${ns}-agent-admin" --clusterrole="$AGENT_CONTROLLER_ROLE" \
    --serviceaccount="${ns}:${SPOKE}-agent-agent" --dry-run=client -o yaml | $side apply -f - >/dev/null
done
if [[ "$MODE" == thorough ]]; then
  # Upstream's control plane lets argocd-server exec into pods (terminal suite).
  P create clusterrole "${NS_PRINCIPAL}-server-exec" --verb=create --resource=pods/exec \
    --dry-run=client -o yaml | P apply -f - >/dev/null
  P create clusterrolebinding "${NS_PRINCIPAL}-server-exec" --clusterrole="${NS_PRINCIPAL}-server-exec" \
    --serviceaccount="${NS_PRINCIPAL}:${HUB}-argocd-server" --dry-run=client -o yaml | P apply -f - >/dev/null
fi
echo "principal: $NS_PRINCIPAL, $AGENT_MANAGED, $AGENT_AUTONOMOUS; agents: $NS_MANAGED_AGENT, $NS_AUTONOMOUS_AGENT$([[ $MODE == smoke ]] && echo ", $NS_APP_MANAGED, $NS_APP_AUTONOMOUS")"

step "Operator: allow cluster-scoped instances in the test namespaces"
for side in "${SIDES[@]}"; do
  srv=$(server_of_side "$side"); hosted=()
  [[ "$P_SERVER" == "$srv" ]] && hosted+=("$NS_PRINCIPAL")
  [[ "$A_SERVER" == "$srv" ]] && hosted+=("$NS_MANAGED_AGENT")
  [[ "$U_SERVER" == "$srv" ]] && hosted+=("$NS_AUTONOMOUS_AGENT")
  orig=$(sv ORIG_CCN "$side"); want=$(join_ns ${orig//,/ } "${hosted[@]}")
  set_ccn "$side" "$want" && CHANGED_CCN+=("$side") && wait_operator "$side" "$want" \
    || die "operator on the $(side_name "$side") cluster did not pick up ARGOCD_CLUSTER_CONFIG_NAMESPACES"
done
echo "done"

# -------------------------------------------------------------- principal -------
# Thorough mode: what upstream's control plane sets in argocd-cm / argocd-rbac-cm.
thorough_principal_extras() {
  [[ "$MODE" == thorough ]] || return 0
  cat <<'EOT'
  extraConfig:
    exec.enabled: "true"
  rbac:
    defaultPolicy: role:admin
    policy: |
      p, role:admin, exec, create, */*, allow
EOT
}
step "Principal: ArgoCD '$HUB' in $NS_PRINCIPAL (Service $PRINCIPAL_SERVICE_TYPE)"
cat <<EOF | P apply -f - >/dev/null
apiVersion: argoproj.io/v1beta1
kind: ArgoCD
metadata:
  name: ${HUB}
  namespace: ${NS_PRINCIPAL}
spec:
  controller:
    enabled: false
  sourceNamespaces:
    - ${AGENT_MANAGED}
    - ${AGENT_AUTONOMOUS}
$(thorough_principal_extras)
  argoCDAgent:
    principal:
      enabled: true
      auth: "mtls:CN=([^,]+)"
      logLevel: debug
      namespace:
        allowedNamespaces:
          - ${AGENT_MANAGED}
          - ${AGENT_AUTONOMOUS}
      tls:
        insecureGenerate: false
      jwt:
        insecureGenerate: false
      server:
        keepAliveMinInterval: 30s
        route:
          enabled: false
        service:
          type: ${PRINCIPAL_SERVICE_TYPE}
    agent:
      enabled: false
EOF

PRINCIPAL_HOST="${PRINCIPAL_ADDRESS:-}"
if [[ -z "$PRINCIPAL_HOST" ]]; then
  if [[ "$PRINCIPAL_SERVICE_TYPE" == LoadBalancer ]]; then
    echo "waiting for the principal's load balancer address"
    lb_addr() { P get svc "$PRINCIPAL_DEPLOY" -n "$NS_PRINCIPAL" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{.status.loadBalancer.ingress[0].ip}' 2>/dev/null; }
    deadline=$((SECONDS + TIMEOUT))
    until [[ -n "$(lb_addr)" ]] || (( SECONDS >= deadline )); do sleep 5; done
    PRINCIPAL_HOST=$(lb_addr)
    [[ -n "$PRINCIPAL_HOST" ]] || die "service/$PRINCIPAL_DEPLOY got no load balancer address in ${TIMEOUT}s"
  else
    PRINCIPAL_HOST="${PRINCIPAL_DEPLOY}.${NS_PRINCIPAL}.svc"
  fi
fi
echo "agents will dial ${PRINCIPAL_HOST}:443"

# ------------------------------------------------------------- certificates -------
step "Certificates and JWT key (openssl, this run only)"
cd "$WORK" || die "no work dir"
san_list() { # name namespace [extra...] -> openssl subjectAltName value
  local name=$1 ns=$2 out="" e; shift 2
  for e in "$name" "$name.$ns" "$name.$ns.svc" "$name.$ns.svc.cluster.local" "$@"; do
    [[ -z "$e" ]] && continue
    if [[ "$e" =~ ^[0-9.]+$ || "$e" == *:* ]]; then out+="IP:$e,"; else out+="DNS:$e,"; fi
  done
  printf '%s' "${out%,}"
}
issue() { # name cn eku san
  openssl req -new -newkey rsa:2048 -nodes -keyout "$1.key" -subj "/CN=$2" -out "$1.csr" 2>/dev/null &&
  printf 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=%s\n%s' \
    "$3" "${4:+subjectAltName=$4}" > "$1.ext" &&
  openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile "$1.ext" -out "$1.crt" 2>/dev/null &&
  openssl pkcs8 -topk8 -nocrypt -in "$1.key" -out "$1.key.p8" && mv "$1.key.p8" "$1.key"
}
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -subj "/CN=${NAME_PREFIX}-ca" -days 2 -sha256 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out ca.crt 2>/dev/null \
  && openssl pkcs8 -topk8 -nocrypt -in ca.key -out ca.key.p8 && mv ca.key.p8 ca.key || die "could not create the CA"
issue principal "$PRINCIPAL_DEPLOY" serverAuth "$(san_list "$PRINCIPAL_DEPLOY" "$NS_PRINCIPAL" "$PRINCIPAL_HOST")" || die "principal cert"
issue proxy "$RESOURCE_PROXY_SVC" serverAuth "$(san_list "$RESOURCE_PROXY_SVC" "$NS_PRINCIPAL")" || die "resource-proxy cert"
issue managed "$AGENT_MANAGED" clientAuth "" || die "managed agent cert"
issue autonomous "$AGENT_AUTONOMOUS" clientAuth "" || die "autonomous agent cert"
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out jwt.key 2>/dev/null || die "JWT key"
for c in principal proxy managed autonomous; do
  openssl verify -CAfile ca.crt "$c.crt" >/dev/null 2>&1 || die "$c.crt does not verify against the CA"
done
echo "principal cert SANs: $(openssl x509 -in principal.crt -noout -ext subjectAltName 2>/dev/null | tail -1 | sed 's/^ *//')"

tls_secret() { # side ns name cert key [ca]
  local side=$1 ns=$2 name=$3
  $side create secret generic "$name" -n "$ns" --type=kubernetes.io/tls \
    --from-file=tls.crt="$4" --from-file=tls.key="$5" --from-file=ca.crt="${6:-ca.crt}" \
    --dry-run=client -o yaml | $side apply -f - >/dev/null
}
tls_secret P "$NS_PRINCIPAL" argocd-agent-ca ca.crt ca.key ca.crt
tls_secret P "$NS_PRINCIPAL" argocd-agent-principal-tls principal.crt principal.key
tls_secret P "$NS_PRINCIPAL" argocd-agent-resource-proxy-tls proxy.crt proxy.key
P create secret generic argocd-agent-jwt -n "$NS_PRINCIPAL" --from-file=jwt.key=jwt.key \
  --dry-run=client -o yaml | P apply -f - >/dev/null
echo "principal secrets created"

step "Principal starts"
if wait_for "deployment/$PRINCIPAL_DEPLOY ready" deploy_ready P "$PRINCIPAL_DEPLOY" "$NS_PRINCIPAL"; then
  pass "principal deployment ready"
else
  fail "principal deployment not ready"; P get pods -n "$NS_PRINCIPAL" -o wide; P logs deploy/"$PRINCIPAL_DEPLOY" -n "$NS_PRINCIPAL" --tail=40 2>&1
  exit 1
fi
logs_have() { # side deploy ns message...
  local side=$1 d=$2 ns=$3 out m; shift 3
  out=$($side logs "deploy/$d" -n "$ns" --tail=500 2>/dev/null) || return 1
  for m in "$@"; do grep -qF "$m" <<<"$out" || return 1; done
}
wait_for "principal startup logs" logs_have P "$PRINCIPAL_DEPLOY" "$NS_PRINCIPAL" \
  "Redis proxy started" "Resource proxy started" "Application informer synced and ready" \
  && pass "principal started its redis proxy, resource proxy and informers" \
  || fail "principal startup log lines missing"

# ----------------------------------------------------------------- agents -------
deploy_agent() { # side mode agentname ns certprefix
  local side=$1 mode=$2 agent=$3 ns=$4 cert=$5
  step "Agent '$agent' ($mode) in $ns"
  tls_secret "$side" "$ns" argocd-agent-client-tls "$cert.crt" "$cert.key"
  $side create secret generic argocd-agent-ca -n "$ns" --from-file=tls.crt=ca.crt --from-file=ca.crt=ca.crt \
    --dry-run=client -o yaml | $side apply -f - >/dev/null
  # Cluster registration on the principal: how it maps the agent to a cluster for Argo CD.
  local config
  b64() { base64 < "$1" | tr -d '\n'; }
  config=$(jq -nc --arg c "$(b64 "$cert.crt")" --arg k "$(b64 "$cert.key")" --arg ca "$(b64 ca.crt)" \
    '{tlsClientConfig: {insecure: false, certData: $c, keyData: $k, caData: $ca}}')
  P create secret generic "cluster-$agent" -n "$NS_PRINCIPAL" \
    --from-literal=name="$agent" \
    --from-literal=server="https://${RESOURCE_PROXY_SVC}.${NS_PRINCIPAL}.svc:9090?agentName=${agent}" \
    --from-file=config=<(printf '%s' "$config") --dry-run=client -o yaml \
    | P label --local -f - argocd.argoproj.io/secret-type=cluster argocd-agent.argoproj-labs.io/agent-name="$agent" -o yaml \
    | P apply -f - >/dev/null
  cat <<EOF | $side apply -f - >/dev/null
apiVersion: argoproj.io/v1beta1
kind: ArgoCD
metadata:
  name: ${SPOKE}
  namespace: ${ns}
spec:
  server:
    enabled: false
  argoCDAgent:
    principal:
      enabled: false
    agent:
      enabled: true
      creds: "mtls:any"
      logLevel: debug
      client:
        principalServerAddress: "${PRINCIPAL_HOST}"
        principalServerPort: "443"
        keepAliveInterval: 50s
        mode: ${mode}
      redis:
        serverAddress: "${SPOKE}-redis:6379"
      tls:
        secretName: argocd-agent-client-tls
        rootCASecretName: argocd-agent-ca
        insecure: false
EOF
  if wait_for "deployment/$AGENT_DEPLOY ready in $ns" deploy_ready "$side" "$AGENT_DEPLOY" "$ns"; then
    pass "$mode agent deployment ready"
  else
    fail "$mode agent deployment not ready"; $side get pods -n "$ns" -o wide; $side logs deploy/"$AGENT_DEPLOY" -n "$ns" --tail=40 2>&1
    return 1
  fi
  if wait_for "$mode agent connected" logs_have "$side" "$AGENT_DEPLOY" "$ns" "Authentication successful" "Connected to argocd-agent"; then
    pass "$mode agent authenticated and connected to the principal"
  else
    fail "$mode agent did not connect"; $side logs deploy/"$AGENT_DEPLOY" -n "$ns" --tail=40 2>&1 | grep -i -E 'error|fail|refused|tls|x509' | tail -10
    return 1
  fi
}
deploy_agent A managed "$AGENT_MANAGED" "$NS_MANAGED_AGENT" managed || exit 1
deploy_agent U autonomous "$AGENT_AUTONOMOUS" "$NS_AUTONOMOUS_AGENT" autonomous || exit 1

step "Principal sees both agents"
for agent in "$AGENT_MANAGED" "$AGENT_AUTONOMOUS"; do
  wait_for "principal connection status for $agent" logs_have P "$PRINCIPAL_DEPLOY" "$NS_PRINCIPAL" \
    "Updated connection status to 'Successful' in Cluster: '$agent'" \
    && pass "principal: connection to $agent Successful" || fail "principal never reported $agent connected"
done

# ------------------------------------------------------------ applications -------
app_status() { $1 get applications.argoproj.io "$2" -n "$3" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null; }
app_is() { [[ "$(app_status "$@")" == "Synced/Healthy" ]]; }
app_manifest() { # name ns destination-json
  cat <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $1
  namespace: $2
spec:
  project: ${PROJECT}
  source:
    repoURL: ${APP_REPO}
    targetRevision: HEAD
    path: ${APP_PATH}
  destination: $3
  syncPolicy:
    automated: {prune: true, selfHeal: true}
EOF
}
project_manifest() { # ns destinations-json sourceNamespaces-json
  cat <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: ${PROJECT}
  namespace: $1
spec:
  sourceRepos: ["*"]
  clusterResourceWhitelist: [{group: "*", kind: "*"}]
  destinations: $2
  sourceNamespaces: $3
EOF
}

smoke_apps() {
  step "Managed mode: Application created on the principal, deployed by the agent"
  project_manifest "$NS_PRINCIPAL" "[{name: ${AGENT_MANAGED}, namespace: ${NS_APP_MANAGED}, server: '*'}]" \
    "[${AGENT_MANAGED}, ${AGENT_AUTONOMOUS}]" | P apply -f - >/dev/null
  app_manifest guestbook-managed "$AGENT_MANAGED" "{name: ${AGENT_MANAGED}, namespace: ${NS_APP_MANAGED}}" | P apply -f - >/dev/null
  if wait_for "guestbook-managed Synced/Healthy on the principal" app_is P guestbook-managed "$AGENT_MANAGED"; then
    pass "managed: Application Synced/Healthy on the principal"
  else
    fail "managed: Application on the principal is '$(app_status P guestbook-managed "$AGENT_MANAGED")'"
    P get applications.argoproj.io guestbook-managed -n "$AGENT_MANAGED" -o jsonpath='{.status.conditions}{"\n"}' 2>&1 | head -5
  fi
  A get applications.argoproj.io guestbook-managed -n "$NS_MANAGED_AGENT" >/dev/null 2>&1 \
    && pass "managed: the agent received the Application" || fail "managed: no Application on the agent cluster"
  wait_for "guestbook deployment on the agent cluster" A rollout status deploy/guestbook-ui -n "$NS_APP_MANAGED" --timeout=10s \
    && pass "managed: guestbook running on the agent cluster" || fail "managed: guestbook not running on the agent cluster"

  step "Autonomous mode: Application created on the agent, reported to the principal"
  project_manifest "$NS_AUTONOMOUS_AGENT" "[{namespace: ${NS_APP_AUTONOMOUS}, server: '*'}]" "[]" | U apply -f - >/dev/null
  app_manifest guestbook-autonomous "$NS_AUTONOMOUS_AGENT" "{server: 'https://kubernetes.default.svc', namespace: ${NS_APP_AUTONOMOUS}}" | U apply -f - >/dev/null
  wait_for "guestbook-autonomous Synced/Healthy on the agent" app_is U guestbook-autonomous "$NS_AUTONOMOUS_AGENT" \
    && pass "autonomous: Application Synced/Healthy on the agent" \
    || fail "autonomous: Application on the agent is '$(app_status U guestbook-autonomous "$NS_AUTONOMOUS_AGENT")'"
  wait_for "guestbook-autonomous Synced/Healthy on the principal" app_is P guestbook-autonomous "$AGENT_AUTONOMOUS" \
    && pass "autonomous: Application visible and Synced/Healthy on the principal" \
    || fail "autonomous: Application on the principal is '$(app_status P guestbook-autonomous "$AGENT_AUTONOMOUS")'"
}

# ------------------------------------------------------------- thorough -------
# KARGS: kubectl flags for one side, so background processes are kubectl itself (killable).
kube_args() {
  case $1 in
    P) KARGS=(--kubeconfig "$PRINCIPAL_KUBECONFIG"); [[ -n "$PRINCIPAL_CONTEXT" ]] && KARGS+=(--context "$PRINCIPAL_CONTEXT") ;;
    A) KARGS=(--kubeconfig "$AGENT_KUBECONFIG"); [[ -n "$AGENT_CONTEXT" ]] && KARGS+=(--context "$AGENT_CONTEXT") ;;
    U) KARGS=(--kubeconfig "$AUTONOMOUS_KUBECONFIG"); [[ -n "$AUTONOMOUS_CONTEXT" ]] && KARGS+=(--context "$AUTONOMOUS_CONTEXT") ;;
  esac
}
local_port_open() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
# port_forward <side> <ns> <svc> <local port> <remote port>: kept up for the whole run.
port_forward() {
  local side=$1 ns=$2 svc=$3 lport=$4 rport=$5
  kube_args "$side"
  ( while :; do kubectl "${KARGS[@]}" port-forward -n "$ns" "svc/$svc" "$lport:$rport" --address 127.0.0.1 \
        >>"$WORK/pf-$lport.log" 2>&1; sleep 1; done ) &
  PF_PIDS+=($!)
  wait_for "port-forward of $svc on 127.0.0.1:$lport" local_port_open "$lport"
}
# copy_secret_key <side> <ns> <from secret> <from key> <to secret> <to key>
copy_secret_key() {
  local side=$1 ns=$2
  $side get secret "$3" -n "$ns" -o json | jq --arg k "$4" --arg name "$5" --arg nk "$6" --arg ns "$ns" \
    '{apiVersion: "v1", kind: "Secret", type: "Opaque", metadata: {name: $name, namespace: $ns}, data: {($nk): .data[$k]}}
     | if .data[$nk] == null then error("key \($k) missing in \($ns)") else . end' | $side apply -f - >/dev/null
}
# The kubeconfig context for one side, renamed to the name upstream's fixture looks for.
context_as() { # side name out
  kube_args "$1"
  kubectl "${KARGS[@]}" config view --raw --minify --flatten -o json | jq --arg n "$2" '
    .clusters[0].name = $n | .users[0].name = $n | .contexts[0].name = $n
    | .contexts[0].context.cluster = $n | .contexts[0].context.user = $n | .["current-context"] = $n' > "$3"
}
# Adds env overrides for the addresses the fixture otherwise takes from LoadBalancer status,
# so the run needs no extra load balancers: principal argocd-server and both Redis instances
# are reached through port-forwards. Fails loudly if upstream's code has moved.
patch_fixture() {
  local f=test/e2e/fixture
  awk '{print} /^\tvar redisTLSEnabled bool$/ {n++; v = (n == 1 ? "E2E_MANAGED_REDIS_ADDR" : "E2E_PRINCIPAL_REDIS_ADDR");
       printf "\tif v := os.Getenv(\"%s\"); v != \"\" {\n\t\tredisAddr = v\n\t}\n", v}' "$f/cluster.go" > "$f/cluster.go.new" \
    && mv "$f/cluster.go.new" "$f/cluster.go"
  if ! grep -qE '^[[:space:]]+"os"$' "$f/argoclient.go"; then
    awk '{print} /^import \($/ && !done {print "\t\"os\""; done=1}' "$f/argoclient.go" > "$f/argoclient.go.new" \
      && mv "$f/argoclient.go.new" "$f/argoclient.go"
  fi
  awk '{print} /^func GetArgoCDServerEndpoint\(k8sClient KubeClient\) \(string, error\) \{$/ {
       print "\tif v := os.Getenv(\"E2E_ARGOCD_SERVER_ENDPOINT\"); v != \"\" {\n\t\treturn v, nil\n\t}"}' "$f/argoclient.go" > "$f/argoclient.go.new" \
    && mv "$f/argoclient.go.new" "$f/argoclient.go"
  # CleanUp (run before and after every test) deletes argocd-gpg-keys-cm on all three
  # instances and waits until it is gone. Our operator owns that ConfigMap and recreates it
  # at once, so every test failed in setup after ~6 minutes (first real run, 12-15). Skip
  # those three deletes when E2E_OPERATOR_MANAGED_GPG_CM is set.
  awk '/^\t\/\/ Delete GPG keys ConfigMap from the principal$/ { print "\tif os.Getenv(\"E2E_OPERATOR_MANAGED_GPG_CM\") == \"\" {"; inblk=1 }
       inblk && /^\t\/\/ Remove known finalizer-containing resources from guestbook ns/ { print "\t}"; inblk=0 }
       {print}' "$f/fixture.go" > "$f/fixture.go.new" && mv "$f/fixture.go.new" "$f/fixture.go"
  [[ $(grep -c 'E2E_MANAGED_REDIS_ADDR\|E2E_PRINCIPAL_REDIS_ADDR' "$f/cluster.go") == 2 &&
     $(grep -c 'E2E_ARGOCD_SERVER_ENDPOINT' "$f/argoclient.go") == 1 &&
     $(grep -c 'E2E_OPERATOR_MANAGED_GPG_CM' "$f/fixture.go") == 1 ]]
}

thorough_run() {
  local tool
  for tool in git go; do command -v "$tool" >/dev/null 2>&1 || die "$tool is required for MODE=thorough"; done

  step "Thorough: what upstream's dev environment sets up"
  local side ns
  for pair in "P $NS_PRINCIPAL" "A $NS_MANAGED_AGENT" "U $NS_AUTONOMOUS_AGENT"; do
    side=${pair%% *}; ns=${pair#* }
    # Argo CD's API server creates the default AppProject. The principal runs one; the managed
    # agent receives it from the principal. The autonomous agent has neither (its ArgoCD runs
    # with server disabled, and projects originate on the agent in autonomous mode), so there
    # it never appears: create it. Waiting first avoids racing the server where it does exist.
    if [[ "$ns" == "$NS_AUTONOMOUS_AGENT" ]]; then
      echo "creating the default AppProject in $ns (autonomous agent: no API server creates it)"
    else
      wait_for "AppProject default in $ns" $side get appproject default -n "$ns" || die "no default AppProject in $ns"
    fi
    cat <<EOF | $side apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: default
  namespace: ${ns}
spec:
  clusterResourceWhitelist: [{group: "*", kind: "*"}]
  destinations: [{namespace: "*", server: "*"}]
  sourceNamespaces: ["*"]
  sourceRepos: ["*"]
EOF
  done
  # Upstream's names for the admin password and the Redis password.
  copy_secret_key P "$NS_PRINCIPAL" "${HUB}-cluster" admin.password argocd-initial-admin-secret password || die "admin password"
  copy_secret_key P "$NS_PRINCIPAL" "${HUB}-redis-initial-password" auth argocd-redis auth || die "principal Redis password"
  copy_secret_key A "$NS_MANAGED_AGENT" "${SPOKE}-redis-initial-password" auth argocd-redis auth || die "managed agent Redis password"
  echo "default AppProjects opened up; argocd-initial-admin-secret and argocd-redis secrets in place"

  step "Thorough: port-forwards and kubeconfig for upstream's fixture"
  port_forward P "$NS_PRINCIPAL" "${HUB}-server" 18443 443 || die "argocd-server port-forward"
  port_forward P "$NS_PRINCIPAL" "${HUB}-redis" 16379 6379 || die "principal Redis port-forward"
  port_forward A "$NS_MANAGED_AGENT" "${SPOKE}-redis" 26379 6379 || die "managed agent Redis port-forward"
  context_as P vcluster-control-plane "$WORK/kc-cp.json" && context_as A vcluster-agent-managed "$WORK/kc-am.json" \
    && context_as U vcluster-agent-autonomous "$WORK/kc-aa.json" || die "could not build the fixture kubeconfig"
  KUBECONFIG="$WORK/kc-cp.json:$WORK/kc-am.json:$WORK/kc-aa.json" kubectl config view --raw --flatten > "$WORK/e2e-kubeconfig" \
    || die "could not merge the fixture kubeconfig"
  chmod 600 "$WORK/e2e-kubeconfig"
  echo "argocd-server 127.0.0.1:18443, principal Redis 127.0.0.1:16379, managed agent Redis 127.0.0.1:26379"

  step "Thorough: argocd-agent ${AGENT_E2E_REF} e2e suites"
  ( cd "$WORK" && git clone -q --depth 1 --branch "$AGENT_E2E_REF" https://github.com/argoproj-labs/argocd-agent.git 2>/dev/null \
      || { git clone -q https://github.com/argoproj-labs/argocd-agent.git && git -C argocd-agent checkout -q "$AGENT_E2E_REF"; } ) \
    || die "could not check out argocd-agent ${AGENT_E2E_REF}"
  ( cd "$WORK/argocd-agent" && patch_fixture ) || die "could not add the endpoint overrides to upstream's fixture (has test/e2e/fixture changed?)"
  mkdir -p "$RESULTS_DIR"
  local regex rc
  regex="^($(printf '%s\n' $AGENT_E2E_TESTS | paste -sd'|' -))\$"
  echo "go test -run '$regex'${AGENT_E2E_SKIP:+ -skip '$AGENT_E2E_SKIP'} (log: $RESULTS_DIR/go-test.log)"
  ( cd "$WORK/argocd-agent" && KUBECONFIG="$WORK/e2e-kubeconfig" ARGOCD_AGENT_IN_CLUSTER=true GOTOOLCHAIN=auto E2E_OPERATOR_MANAGED_GPG_CM=true \
      E2E_ARGOCD_SERVER_ENDPOINT=127.0.0.1:18443 E2E_PRINCIPAL_REDIS_ADDR=127.0.0.1:16379 E2E_MANAGED_REDIS_ADDR=127.0.0.1:26379 \
      go test -count=1 -v -timeout "$AGENT_E2E_TIMEOUT" -run "$regex" ${AGENT_E2E_SKIP:+-skip "$AGENT_E2E_SKIP"} ./test/e2e/ ) 2>&1 | tee "$RESULTS_DIR/go-test.log"
  rc=${PIPESTATUS[0]}
  local npass nfail nskip
  npass=$(grep -c -E '^ +--- PASS:' "$RESULTS_DIR/go-test.log"); nfail=$(grep -c -E '^ +--- FAIL:' "$RESULTS_DIR/go-test.log")
  nskip=$(grep -c -E '^ +--- SKIP:' "$RESULTS_DIR/go-test.log")
  echo; echo "upstream e2e: ${npass} passed, ${nfail} failed, ${nskip} skipped (go test exit ${rc})"
  grep -E '^ +--- FAIL:' "$RESULTS_DIR/go-test.log" | sed 's/^ */  /'
  if [[ $rc -eq 0 ]]; then pass "argocd-agent ${AGENT_E2E_REF} e2e: ${npass} passed, ${nskip} skipped"
  else fail "argocd-agent ${AGENT_E2E_REF} e2e: ${nfail} failed (see $RESULTS_DIR/go-test.log)"; fi
}

if [[ "$MODE" == thorough ]]; then thorough_run; else smoke_apps; fi

# ----------------------------------------------------------------- result -------
echo; echo "=== Result: ${#PASSED[@]} passed, ${#FAILED[@]} failed"
printf '  FAIL: %s\n' "${FAILED[@]+"${FAILED[@]}"}" | grep -v '^  FAIL: $' || true
[[ ${#FAILED[@]} -eq 0 ]]
