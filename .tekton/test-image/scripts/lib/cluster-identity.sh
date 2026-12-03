#!/bin/bash
# Task-log bundles are pushed to a public Quay repository, so they must never carry a
# kubeconfig, token or password. What a debugger needs is which cluster it was, not a way
# into it: this writes the API server, cluster ID, infrastructure name, version and
# console URL, read through the current kubeconfig, and nothing that can log in.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/cluster-identity.sh"
#   write_cluster_identity /tmp/task-logs/cluster-identity.txt

write_cluster_identity() {
    local out=$1
    [[ -n "${KUBECONFIG:-}" && -f "${KUBECONFIG}" ]] || return 0
    local q=(timeout 20 oc --request-timeout=15s)
    {
        echo "# Which cluster this ran against. Credentials are deliberately not recorded."
        echo "api_server: $(oc config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)"
        echo "cluster_id: $("${q[@]}" get clusterversion version -o jsonpath='{.spec.clusterID}' 2>/dev/null)"
        echo "infrastructure_name: $("${q[@]}" get infrastructure cluster -o jsonpath='{.status.infrastructureName}' 2>/dev/null)"
        echo "platform: $("${q[@]}" get infrastructure cluster -o jsonpath='{.status.platformStatus.type}' 2>/dev/null)"
        echo "openshift_version: $("${q[@]}" get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null)"
        echo "console_url: $("${q[@]}" whoami --show-console 2>/dev/null)"
    } > "${out}"
}
