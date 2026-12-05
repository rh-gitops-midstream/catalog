#!/bin/bash
# Works around a product bug so it doesn't take whole suites down with it: on OCP 5.0
# clusters the Dex pod of the default Argo CD often crash-loops right after a cold install.
#
# The copyutil init container copies the ~340 MB argocd binary into the shared emptyDir
# under Dex's own 256Mi memory limit; on a cold node the page cache pushes the container
# over it and the kernel kills `cp`. The retry runs `cp -n`, which keeps the partial file,
# and Dex then exits 139 for the life of the pod. A new pod (fresh emptyDir, warm node)
# copies in full. Seen on 1.22.5 and 1.23.0 builds since 2026-11-26.
#
# With Dex down, the default instance never reaches Available, so sanity fails on SSO and
# the parallel suite's BeforeSuite skips every spec. This replaces the pod (at most twice)
# and says so loudly; the bug itself still needs fixing in argocd-operator.
#
# `oc rollout status` alone is not enough: right after an install or upgrade the operator can
# still be about to replace the Dex pod, so the check passes on the old pod and the new one
# crash-loops a minute later (rc-1-23-0-1-hcp-upgrade-ocp50-m4kx9). So a ready rollout must
# also stay crash-free for a short while, and the suites that need Dex call this again first.
#
# Replacing the pod is the fallback. First the check raises the memory limit on the ArgoCD
# CR: spec.sso.dex.resources sets the limits of both Dex and copyutil (argocd-operator
# getDexResources), and gitops-operator only fills in its 256Mi default when the field is
# empty, so a raised limit stays. Only the limit goes up; the request, and with it
# scheduling, stays as it was.
#
# The upgrade suite installs the old version and waits for the default instance inside one
# Ginkgo run, so nothing here runs between the two; both upgrade baselines of v1.23.0-2 failed
# that way with SSO Pending (rc-1-23-0-2-hive-upgrade-ocp50-bww7n). For that suite,
# start_dex_memory_watch raises the limit on every Dex-enabled ArgoCD as soon as it appears.
#
# No suite asserts the default instance's Dex resources; 1-064 and 1-075 check 256Mi on
# instances of their own, which neither function touches outside the upgrade suite.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/dex-copy-oom.sh"
#   recover_dex_copy_oom [namespace] [deployment]
#   start_dex_memory_watch; ...; stop_dex_memory_watch

# Enough for the copy's page cache: the binary is ~342Mi, read and written, plus Dex.
DEX_MEMORY_LIMIT="${DEX_MEMORY_LIMIT:-1Gi}"

# Kubernetes memory quantity to bytes; anything unparseable counts as 0, so it gets raised.
_DEX_JQ_BYTES='def bytes: (capture("^(?<n>[0-9.]+)(?<u>[KMGT]i?|)$") // {n: "0", u: ""})
    | (.n | tonumber) * ({"": 1, K: 1e3, M: 1e6, G: 1e9, T: 1e12,
                          Ki: 1024, Mi: 1048576, Gi: 1073741824, Ti: 1099511627776}[.u]);'

recover_dex_copy_oom() {
    local ns=${1:-openshift-gitops}
    local deploy=${2:-openshift-gitops-dex-server}

    if ! oc get deployment "$deploy" -n "$ns" &>/dev/null; then
        echo "dex check: no deployment/$deploy in $ns, nothing to do"
        return 0
    fi

    raise_dex_memory_limit "$ns" "${deploy%-dex-server}"

    local selector
    selector=$(oc get deployment "$deploy" -n "$ns" \
        -o go-template='{{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}' 2>/dev/null)
    selector=${selector%,}

    local attempt
    for attempt in 1 2 3; do
        if oc rollout status "deployment/$deploy" -n "$ns" --timeout=3m &>/dev/null \
            && sleep 45 && ! _dex_pods_crashing "$ns" "$selector" \
            && oc rollout status "deployment/$deploy" -n "$ns" --timeout=3m &>/dev/null; then
            [[ $attempt -gt 1 ]] && echo "dex check: $deploy is ready after replacing its pod $((attempt - 1)) time(s)"
            [[ $attempt -eq 1 ]] && echo "dex check: $deploy is ready"
            return 0
        fi
        [[ $attempt -eq 3 ]] && break

        echo "::warning::$deploy is not ready or keeps crashing; likely the known Dex copyutil OOM (partial /shared/argocd-dex). Replacing the pod (attempt $attempt of 2)."
        oc get pods -n "$ns" -l "$selector" -o wide 2>/dev/null || true
        oc get pods -n "$ns" -l "$selector" -o go-template='{{range .items}}{{.metadata.name}}:{{range .status.initContainerStatuses}} init {{.name}} restarts={{.restartCount}}{{with .lastState.terminated}} last={{.reason}}/{{.exitCode}}{{end}};{{end}}{{range .status.containerStatuses}} {{.name}} restarts={{.restartCount}}{{with .lastState.terminated}} last={{.reason}}/{{.exitCode}}{{end}};{{end}}{{"\n"}}{{end}}' 2>/dev/null || true
        oc delete pod -n "$ns" -l "$selector" --wait=false || true
        sleep 10
    done

    echo "::warning::$deploy is still not ready after replacing its pod twice; continuing, the suites will report it"
    oc get pods -n "$ns" -l "$selector" -o wide 2>/dev/null || true
    return 0
}

# True when a pod of the selector is crash-looping or its last run ended in SIGSEGV (139),
# which is how a truncated /shared/argocd-dex fails.
_dex_pods_crashing() {
    local ns=$1 selector=$2
    oc get pods -n "$ns" -l "$selector" \
        -o go-template='{{range .items}}{{range .status.containerStatuses}}{{with .state.waiting}}{{.reason}}{{"\n"}}{{end}}{{with .lastState.terminated}}exit={{.exitCode}}{{"\n"}}{{end}}{{end}}{{end}}' \
        2>/dev/null | grep -qE '^(CrashLoopBackOff|exit=139)$'
}

# Raises spec.sso.dex.resources.limits.memory of one ArgoCD to DEX_MEMORY_LIMIT, unless Dex
# is not its SSO provider or the limit is already at least that. Sets a 128Mi request only
# where there is none, since a limit alone would make the request equal to it.
raise_dex_memory_limit() {
    local ns=$1 name=$2 cr
    cr=$(oc get argocd "$name" -n "$ns" -o json 2>/dev/null) || return 0
    _dex_memory_patch "$cr" >/dev/null || return 0
    echo "::warning::raising the Dex memory limit of argocd/$name in $ns to ${DEX_MEMORY_LIMIT} (workaround for the copyutil OOM)"
    oc patch argocd "$name" -n "$ns" --type=merge -p "$(_dex_memory_patch "$cr")" || true
}

# Prints the merge patch for one ArgoCD's JSON, or fails when none is needed.
_dex_memory_patch() {
    local want
    want=$(_mem_bytes "$DEX_MEMORY_LIMIT")
    jq -ce --argjson want "$want" --arg limit "$DEX_MEMORY_LIMIT" "$_DEX_JQ_BYTES"'
        select(.spec.sso.provider == "dex")
        | .spec.sso.dex.resources as $r
        | select((($r.limits.memory // "0") | bytes) < $want)
        | {spec: {sso: {dex: {resources: (
              {limits: {memory: $limit}}
              + (if $r.requests.memory then {} else {requests: {memory: "128Mi"}} end))}}}}
    ' <<<"$1"
}

_mem_bytes() {
    jq -rn --arg v "$1" "$_DEX_JQ_BYTES"' $v | bytes'
}

# For the upgrade suite only: every 10s, raise the limit on any Dex-enabled ArgoCD in the
# cluster, so the instances the suite creates and the operator's default one get it before
# their first copy or right after it. Stop it before the next suite, whose own instances
# must keep what they set.
start_dex_memory_watch() {
    (
        while :; do
            oc get argocd -A -o json 2>/dev/null | jq -c '.items[]' 2>/dev/null | while read -r cr; do
                _dex_memory_patch "$cr" >/dev/null || continue
                raise_dex_memory_limit "$(jq -r .metadata.namespace <<<"$cr")" "$(jq -r .metadata.name <<<"$cr")"
            done
            sleep 10
        done
    ) &
    DEX_MEMORY_WATCH_PID=$!
    echo "dex memory watch: started (pid $DEX_MEMORY_WATCH_PID)"
}

stop_dex_memory_watch() {
    [[ -n "${DEX_MEMORY_WATCH_PID:-}" ]] || return 0
    kill "$DEX_MEMORY_WATCH_PID" 2>/dev/null
    wait "$DEX_MEMORY_WATCH_PID" 2>/dev/null
    unset DEX_MEMORY_WATCH_PID
    echo "dex memory watch: stopped"
}
