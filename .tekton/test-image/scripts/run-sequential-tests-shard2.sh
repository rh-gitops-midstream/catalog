#!/bin/bash
set -x

# Sequential ginkgo tests for the gitops-operator (shard 2 of 2).
# Env vars expected: TEST_REPO_URL, BRANCH, KUBECONFIG

# shellcheck source=./lib/load-skip-patterns.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/load-skip-patterns.sh"
# shellcheck source=./lib/dex-copy-oom.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dex-copy-oom.sh"

# Every spec's clean-slate step waits for the default Argo CD to be Available, which needs Dex.
recover_dex_copy_oom openshift-gitops openshift-gitops-dex-server

export TEST_DIR="${TEST_DIR:-./test/openshift/e2e/ginkgo/sequential}"
export PROCS="${PROCS:-1}"
# About 70 specs each since the shards cover every file (they ran ~40 before).
export TIMEOUT="${TIMEOUT:-180m}"

# Every 2nd spec file of TEST_DIR, in name order, starting with file 2. run-e2e-tests.sh
# lists the files after checking out the test branch, so new and renamed tests are
# always in one of the two shards.
export SHARD_INDEX=2
export SHARD_COUNT=2

load_ginkgo_skip_patterns /usr/local/config/skip-sequential.txt

/usr/local/bin/run-e2e-tests.sh
exit $?
