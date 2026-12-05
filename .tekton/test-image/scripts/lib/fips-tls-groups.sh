#!/bin/bash
# Works around a product bug so it doesn't take whole suites down with it: on FIPS clusters the
# 1.23.0 gitops-plugin crash-loops with
#   AH02407: "SSLOpenSSLConfCmd Groups X25519MLKEM768:X25519:secp256r1:secp384r1" failed
#
# Since gitops-operator #1347 the operator writes the cluster TLS profile's groups into the
# plugin's httpd config. With no tlsSecurityProfile on apiserver/cluster that is the Intermediate
# default compiled into the operator, which lists X25519MLKEM768 and X25519. RHEL's FIPS provider
# has neither, and OpenSSL rejects the whole Groups list if one group is unavailable. The plugin
# never becomes Ready, so every sequential spec that waits for the operator namespace times out
# and both shards hit the suite timeout (rc-1-23-0-1-hive-ocp418-fips-sr7nq).
#
# A Custom profile with the Intermediate ciphers and no groups makes the operator leave the Groups
# line out, as 1.22 did, and OpenSSL then picks FIPS groups itself. Ciphers and the minimum version
# still propagate, so the TLS-profile code stays exercised. OpenShift's own operators filter groups
# for FIPS with library-go's crypto.FIPSApprovedTLSGroups; the operator does not yet.
#
# Hive clusters only: a hosted cluster's apiserver/cluster is reconciled from its HostedCluster on
# the hub, so a patch from inside would be reverted. The hosted legs run no sequential suites.
#
# Must happen before the operator is installed: it reads the profile at startup. On 4.18 the
# Custom profile is usually a no-op for the platform (same ciphers and minimum version as
# Intermediate, and 4.18 has no groups field), so kube-apiserver does not roll out at all; where it
# does, the settle check below waits for it. Remove once the operator filters groups on FIPS.
#
# Usage:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/fips-tls-groups.sh"
#   apply_fips_tls_groups_workaround

# Channels whose operator writes the Groups line. Space-separated.
FIPS_TLS_GROUPS_CHANNELS="${FIPS_TLS_GROUPS_CHANNELS:-gitops-1.23}"

apply_fips_tls_groups_workaround() {
    local xtrace=""
    [[ $- == *x* ]] && xtrace=1 && set +x

    _fips_tls_groups_apply
    local rc=$?

    [[ -n "$xtrace" ]] && set -x
    return $rc
}

_fips_tls_groups_apply() {
    local channel=${OPERATOR_CHANNEL:-}
    if [[ " ${FIPS_TLS_GROUPS_CHANNELS} " != *" ${channel} "* ]]; then
        echo "fips tls groups: channel '${channel}' not affected, nothing to do"
        return 0
    fi

    if [[ "$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}' 2>/dev/null)" == External ]]; then
        echo "fips tls groups: hosted control plane, apiserver/cluster is managed from the hub; skipping"
        return 0
    fi

    # install-config is authoritative (fips is install-time only); the installer's
    # 99-worker-fips MachineConfig is the fallback, as in hive-ops' suite leg.
    local ic fips=false
    ic=$(oc get configmap cluster-config-v1 -n kube-system -o jsonpath='{.data.install-config}' 2>/dev/null || true)
    if [[ -n "$ic" ]]; then
        grep -qE '^fips:[[:space:]]*true[[:space:]]*$' <<<"$ic" && fips=true
    elif oc get machineconfig 99-worker-fips >/dev/null 2>&1; then
        fips=true
    fi
    if [[ "$fips" != true ]]; then
        echo "fips tls groups: cluster is not FIPS, nothing to do"
        return 0
    fi

    local current
    current=$(oc get apiserver cluster -o json | jq -c '.spec.tlsSecurityProfile // {}')
    if [[ "$current" != "{}" && "$current" != '{"type":"Intermediate","intermediate":{}}' ]]; then
        if jq -e '.type == "Custom" and ((.custom.groups // []) | length == 0)' <<<"$current" >/dev/null; then
            echo "fips tls groups: Custom profile without groups already set"
        else
            echo "fips tls groups: WARNING: apiserver/cluster already has tlsSecurityProfile $current; leaving it alone"
            return 0
        fi
    else
        echo "::warning::FIPS cluster on ${channel}: setting a Custom TLS profile without groups so gitops-plugin can start (1.23 AH02407 workaround)"
        local before
        before=$(oc get kubeapiserver cluster -o jsonpath='{.status.latestAvailableRevision}')
        oc patch apiserver cluster --type=merge -p '{"spec":{"tlsSecurityProfile":{"type":"Custom","custom":{
            "minTLSVersion":"VersionTLS12",
            "ciphers":["TLS_AES_128_GCM_SHA256","TLS_AES_256_GCM_SHA384","TLS_CHACHA20_POLY1305_SHA256",
                       "ECDHE-ECDSA-AES128-GCM-SHA256","ECDHE-RSA-AES128-GCM-SHA256",
                       "ECDHE-ECDSA-AES256-GCM-SHA384","ECDHE-RSA-AES256-GCM-SHA384",
                       "ECDHE-ECDSA-CHACHA20-POLY1305","ECDHE-RSA-CHACHA20-POLY1305"]}}}}'

        # kube-apiserver only rolls out if the effective config changed, which on 4.18 it
        # usually does not (rc-…-95m9r stayed on its revision for 10m). Give it 3 minutes to
        # start one so the settle check below does not pass on the old revision mid-change.
        local i rev=""
        for i in $(seq 1 12); do
            rev=$(oc get kubeapiserver cluster -o jsonpath='{.status.latestAvailableRevision}' 2>/dev/null)
            [[ -n "$rev" && -n "$before" && "$rev" -gt "$before" ]] && break
            sleep 15
        done
        if [[ -n "$rev" && -n "$before" && "$rev" -gt "$before" ]]; then
            echo "fips tls groups: kube-apiserver rolling out revision $rev"
        else
            echo "fips tls groups: no kube-apiserver rollout (effective config unchanged)"
        fi
    fi

    # Settled means: every control-plane node on the latest kube-apiserver revision, the
    # API-serving operators done progressing, and OLM's package server answering again,
    # since the Subscription needs it right after this.
    local why=""
    for i in $(seq 1 180); do
        why=""
        local latest behind
        latest=$(oc get kubeapiserver cluster -o jsonpath='{.status.latestAvailableRevision}' 2>/dev/null)
        behind=$(oc get kubeapiserver cluster -o json 2>/dev/null \
            | jq -r --argjson l "${latest:-0}" '[.status.nodeStatuses[]? | select(.currentRevision != $l) | .nodeName] | join(",")')
        [[ -z "$latest" ]] && why="cannot read kubeapiserver status"
        [[ -z "$why" && -n "$behind" ]] && why="kube-apiserver revision $latest pending on $behind"
        if [[ -z "$why" ]]; then
            local co
            co=$(oc get clusteroperators kube-apiserver openshift-apiserver authentication -o json 2>/dev/null \
                | jq -r '[.items[] | select(([.status.conditions[]? | select(.type=="Progressing" and .status=="True")] | length > 0)
                                      or ([.status.conditions[]? | select(.type=="Available" and .status=="True")] | length == 0))
                          | .metadata.name] | join(",")')
            [[ -n "$co" ]] && why="still progressing: $co"
        fi
        if [[ -z "$why" ]] && ! oc get packagemanifests -n openshift-marketplace >/dev/null 2>&1; then
            why="OLM package server not serving packagemanifests"
        fi
        if [[ -z "$why" ]]; then
            echo "fips tls groups: cluster settled on the Custom TLS profile"
            return 0
        fi
        (( i % 4 == 1 )) && echo "  [$i/180] waiting: ${why:0:160}"
        sleep 15
    done
    echo "::error::fips tls groups: cluster did not settle within 45m: $why"
    return 1
}
