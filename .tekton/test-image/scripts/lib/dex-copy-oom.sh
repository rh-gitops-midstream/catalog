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
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/dex-copy-oom.sh"
#   recover_dex_copy_oom [namespace] [deployment]

recover_dex_copy_oom() {
    local ns=${1:-openshift-gitops}
    local deploy=${2:-openshift-gitops-dex-server}

    if ! oc get deployment "$deploy" -n "$ns" &>/dev/null; then
        echo "dex check: no deployment/$deploy in $ns, nothing to do"
        return 0
    fi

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
