#!/usr/bin/env bash
# Argo CD agent smoke test for OpenShift GitOps, across two clusters (or one).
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
# Requires: bash, kubectl, OpenSSL 1.1.1+ (not macOS LibreSSL: brew install openssl@3), jq,
# base64. Exit code 0 means every check passed.

set -uo pipefail

PRINCIPAL_KUBECONFIG="${PRINCIPAL_KUBECONFIG:-${KUBECONFIG:-$HOME/.kube/config}}"
AGENT_KUBECONFIG="${AGENT_KUBECONFIG:-$PRINCIPAL_KUBECONFIG}"
PRINCIPAL_CONTEXT="${PRINCIPAL_CONTEXT:-}"
AGENT_CONTEXT="${AGENT_CONTEXT:-}"
NAME_PREFIX="${NAME_PREFIX:-agent-smoke}"
APP_REPO="${APP_REPO:-https://github.com/argoproj/argocd-example-apps}"
APP_PATH="${APP_PATH:-guestbook}"
TIMEOUT="${TIMEOUT:-300}"
KEEP="${KEEP:-false}"

HUB=argocd-hub          # principal ArgoCD instance name
SPOKE=argocd-spoke      # agent ArgoCD instance name (one per agent namespace)
NS_PRINCIPAL="${NAME_PREFIX}-principal"
AGENT_MANAGED="${NAME_PREFIX}-managed"          # agent name = its namespace on the hub
AGENT_AUTONOMOUS="${NAME_PREFIX}-autonomous"
NS_MANAGED_AGENT="${NAME_PREFIX}-managed-agent"
NS_AUTONOMOUS_AGENT="${NAME_PREFIX}-autonomous-agent"
NS_APP_MANAGED="${NAME_PREFIX}-app-managed"
NS_APP_AUTONOMOUS="${NAME_PREFIX}-app-autonomous"
PROJECT="agent-smoke-project"
PRINCIPAL_DEPLOY="${HUB}-agent-principal"
AGENT_DEPLOY="${SPOKE}-agent-agent"
RESOURCE_PROXY_SVC="${HUB}-agent-principal-resource-proxy"

P() { kubectl --kubeconfig "$PRINCIPAL_KUBECONFIG" ${PRINCIPAL_CONTEXT:+--context "$PRINCIPAL_CONTEXT"} "$@"; }
A() { kubectl --kubeconfig "$AGENT_KUBECONFIG" ${AGENT_CONTEXT:+--context "$AGENT_CONTEXT"} "$@"; }

PASSED=() FAILED=()
step() { echo; echo "=== $*"; }
pass() { echo "PASS: $*"; PASSED+=("$*"); }
fail() { echo "FAIL: $*"; FAILED+=("$*"); }
die()  { echo "ERROR: $*" >&2; exit 2; }

# deploy_ready <side> <deployment> <namespace>
deploy_ready() { [[ "$($1 get deploy "$2" -n "$3" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" == 1 ]]; }
# side_name P|A -> principal|agent
side_name() { [[ $1 == P ]] && echo principal || echo agent; }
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
[[ -n "$P_SERVER" && -n "$A_SERVER" ]] || die "could not read the API server of both clusters (check the kubeconfigs and contexts)"
SAME_CLUSTER=false; [[ "$P_SERVER" == "$A_SERVER" ]] && SAME_CLUSTER=true
PRINCIPAL_SERVICE_TYPE="${PRINCIPAL_SERVICE_TYPE:-$([[ $SAME_CLUSTER == true ]] && echo ClusterIP || echo LoadBalancer)}"

echo "principal cluster: $P_SERVER"
echo "agent cluster:     $A_SERVER$([[ $SAME_CLUSTER == true ]] && echo "  (same cluster)")"
echo "principal Service: $PRINCIPAL_SERVICE_TYPE"
if [[ "${AGENT_SMOKE_CONFIRM:-}" != "${P_SERVER},${A_SERVER}" ]]; then
  echo
  echo "This creates and later deletes namespaces ${NAME_PREFIX}-* and Argo CD instances on those"
  echo "clusters, changes the GitOps operator's ARGOCD_CLUSTER_CONFIG_NAMESPACES while it runs,"
  [[ "$PRINCIPAL_SERVICE_TYPE" == LoadBalancer ]] && echo "and creates a cloud load balancer for the principal (billable while it exists)."
  echo "To go ahead, run again with:"
  echo "  AGENT_SMOKE_CONFIRM='${P_SERVER},${A_SERVER}' $0"
  exit 1
fi
if [[ $SAME_CLUSTER == false && "$PRINCIPAL_SERVICE_TYPE" == ClusterIP && -z "${PRINCIPAL_ADDRESS:-}" ]]; then
  die "PRINCIPAL_SERVICE_TYPE=ClusterIP across two clusters needs PRINCIPAL_ADDRESS (agents cannot reach a ClusterIP)"
fi

for side in P A; do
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
for side in P A; do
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
cleanup() {
  local rc=$?
  rm -rf "$WORK"
  if [[ "$KEEP" == true ]]; then
    echo; echo "KEEP=true: leaving the test resources and operator setting in place"
    return $rc
  fi
  echo; echo "=== Cleanup"
  A delete argocd "$SPOKE" -n "$NS_MANAGED_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete argocd "$SPOKE" -n "$NS_AUTONOMOUS_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete argocd "$HUB" -n "$NS_PRINCIPAL" --ignore-not-found --wait=false >/dev/null 2>&1
  sleep 10
  A delete applications.argoproj.io --all -n "$NS_MANAGED_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete applications.argoproj.io --all -n "$NS_AUTONOMOUS_AGENT" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete applications.argoproj.io --all -n "$AGENT_MANAGED" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete applications.argoproj.io --all -n "$AGENT_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete ns "$NS_MANAGED_AGENT" "$NS_AUTONOMOUS_AGENT" "$NS_APP_MANAGED" "$NS_APP_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  P delete ns "$NS_PRINCIPAL" "$AGENT_MANAGED" "$AGENT_AUTONOMOUS" --ignore-not-found --wait=false >/dev/null 2>&1
  A delete clusterrolebinding "${NS_MANAGED_AGENT}-admin" "${NS_AUTONOMOUS_AGENT}-admin" --ignore-not-found >/dev/null 2>&1
  local side
  for side in "${CHANGED_CCN[@]}"; do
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
for ns in "$NS_MANAGED_AGENT" "$NS_AUTONOMOUS_AGENT"; do
  A create ns "$ns" --dry-run=client -o yaml | A apply -f - >/dev/null
done
for ns in "$NS_APP_MANAGED" "$NS_APP_AUTONOMOUS"; do
  A create ns "$ns" --dry-run=client -o yaml | A apply -f - >/dev/null
  A label ns "$ns" argocd.argoproj.io/managed-by-cluster-argocd="$SPOKE" --overwrite >/dev/null
done
# As in 1-053: the gitops-operator narrows the application controller's cluster role, so
# the agents' controllers get admin to deploy the app.
for ns in "$NS_MANAGED_AGENT" "$NS_AUTONOMOUS_AGENT"; do
  A create clusterrolebinding "${ns}-admin" --clusterrole=admin \
    --serviceaccount="${ns}:${SPOKE}-argocd-application-controller" --dry-run=client -o yaml | A apply -f - >/dev/null
done
echo "principal: $NS_PRINCIPAL, $AGENT_MANAGED, $AGENT_AUTONOMOUS; agents: $NS_MANAGED_AGENT, $NS_AUTONOMOUS_AGENT, $NS_APP_MANAGED, $NS_APP_AUTONOMOUS"

step "Operator: allow cluster-scoped instances in the test namespaces"
if [[ $SAME_CLUSTER == true ]]; then
  orig=$(sv ORIG_CCN P); want=$(join_ns ${orig//,/ } "$NS_PRINCIPAL" "$NS_MANAGED_AGENT" "$NS_AUTONOMOUS_AGENT")
  set_ccn P "$want" && CHANGED_CCN+=(P) && wait_operator P "$want" || die "operator did not pick up ARGOCD_CLUSTER_CONFIG_NAMESPACES"
else
  orig=$(sv ORIG_CCN P); want=$(join_ns ${orig//,/ } "$NS_PRINCIPAL")
  set_ccn P "$want" && CHANGED_CCN+=(P) && wait_operator P "$want" || die "principal operator did not pick up ARGOCD_CLUSTER_CONFIG_NAMESPACES"
  orig=$(sv ORIG_CCN A); want=$(join_ns ${orig//,/ } "$NS_MANAGED_AGENT" "$NS_AUTONOMOUS_AGENT")
  set_ccn A "$want" && CHANGED_CCN+=(A) && wait_operator A "$want" || die "agent operator did not pick up ARGOCD_CLUSTER_CONFIG_NAMESPACES"
fi
echo "done"

# -------------------------------------------------------------- principal -------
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
deploy_agent() { # mode agentname ns certprefix
  local mode=$1 agent=$2 ns=$3 cert=$4
  step "Agent '$agent' ($mode) in $ns"
  tls_secret A "$ns" argocd-agent-client-tls "$cert.crt" "$cert.key"
  A create secret generic argocd-agent-ca -n "$ns" --from-file=tls.crt=ca.crt --from-file=ca.crt=ca.crt \
    --dry-run=client -o yaml | A apply -f - >/dev/null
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
  cat <<EOF | A apply -f - >/dev/null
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
  if wait_for "deployment/$AGENT_DEPLOY ready in $ns" deploy_ready A "$AGENT_DEPLOY" "$ns"; then
    pass "$mode agent deployment ready"
  else
    fail "$mode agent deployment not ready"; A get pods -n "$ns" -o wide; A logs deploy/"$AGENT_DEPLOY" -n "$ns" --tail=40 2>&1
    return 1
  fi
  if wait_for "$mode agent connected" logs_have A "$AGENT_DEPLOY" "$ns" "Authentication successful" "Connected to argocd-agent"; then
    pass "$mode agent authenticated and connected to the principal"
  else
    fail "$mode agent did not connect"; A logs deploy/"$AGENT_DEPLOY" -n "$ns" --tail=40 2>&1 | grep -i -E 'error|fail|refused|tls|x509' | tail -10
    return 1
  fi
}
deploy_agent managed "$AGENT_MANAGED" "$NS_MANAGED_AGENT" managed || exit 1
deploy_agent autonomous "$AGENT_AUTONOMOUS" "$NS_AUTONOMOUS_AGENT" autonomous || exit 1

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
project_manifest "$NS_AUTONOMOUS_AGENT" "[{namespace: ${NS_APP_AUTONOMOUS}, server: '*'}]" "[]" | A apply -f - >/dev/null
app_manifest guestbook-autonomous "$NS_AUTONOMOUS_AGENT" "{server: 'https://kubernetes.default.svc', namespace: ${NS_APP_AUTONOMOUS}}" | A apply -f - >/dev/null
wait_for "guestbook-autonomous Synced/Healthy on the agent" app_is A guestbook-autonomous "$NS_AUTONOMOUS_AGENT" \
  && pass "autonomous: Application Synced/Healthy on the agent" \
  || fail "autonomous: Application on the agent is '$(app_status A guestbook-autonomous "$NS_AUTONOMOUS_AGENT")'"
wait_for "guestbook-autonomous Synced/Healthy on the principal" app_is P guestbook-autonomous "$AGENT_AUTONOMOUS" \
  && pass "autonomous: Application visible and Synced/Healthy on the principal" \
  || fail "autonomous: Application on the principal is '$(app_status P guestbook-autonomous "$AGENT_AUTONOMOUS")'"

# ----------------------------------------------------------------- result -------
echo; echo "=== Result: ${#PASSED[@]} passed, ${#FAILED[@]} failed"
printf '  FAIL: %s\n' "${FAILED[@]+"${FAILED[@]}"}" | grep -v '^  FAIL: $' || true
[[ ${#FAILED[@]} -eq 0 ]]
