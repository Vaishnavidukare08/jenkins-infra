#!/bin/bash
# Deploys the Cluster Observability Operator (COO) and runs its UI plugin / distributed tracing tests with the
# ocp-coo playbook of ocp4-playbooks-extras. The playbook writes /root/coo-results/e2e-output.txt and
# e2e-summary.txt (last line "N pass, N fail, N skip") on the bastion, which scripts/operator/ote/run-playbook-tests.sh reports.
#
# Needs:    WORKSPACE, BASTION_IP
# Optional: COO_CATALOGSOURCE_IMAGE   custom FBC index image (empty = default redhat-operators catalog)
#           COO_CHANNEL               (default: stable)
#           COO_CLUSTER_LOGGING_CHANNEL, COO_LOKI_CHANNEL   channels of the logging stack the logging plugin needs
#                                     (default: the ones in examples/ocp_coo_vars.yaml)
#           ENABLE_LOGGING_UIPLUGIN   (default: true when COS_STANDARD_KEY and COS_STANDARD_SECRET are set, else false)
#           ENABLE_DISTRIBUTED_TRACING_UIPLUGIN, ENABLE_TROUBLESHOOTINGPANEL_UIPLUGIN,
#           ENABLE_MONITORING_UIPLUGIN, ENABLE_PERSES_DASHBOARD   (default: true)
#           COS_STANDARD_KEY, COS_STANDARD_SECRET   S3 (IBM COS) credentials for the LokiStack bucket (logging plugin)
#           COS_ENDPOINT, COS_REGION, COS_BUCKET
#           COO_ENABLE_GLOBAL_SECRET  true to merge podman-secret into the pull secret (default: false)
set -uo pipefail

RESULTS_DIR="/root/coo-results"
KEY="${WORKSPACE}/deploy/id_rsa"
SSH_OPTS=(-o StrictHostKeyChecking=no -o ServerAliveInterval=30 -i "${KEY}")

COO_IMAGE="${COO_CATALOGSOURCE_IMAGE:-}"
COS_ENDPOINT="${COS_ENDPOINT:-https://s3.jp-tok.cloud-object-storage.appdomain.cloud}"
COS_REGION="${COS_REGION:-jp-tok}"
COS_BUCKET="${COS_BUCKET:-cos-standard-upi-validation}"

have_cos=false
if [ -n "${COS_STANDARD_KEY:-}" ] && [ -n "${COS_STANDARD_SECRET:-}" ]; then have_cos=true; fi
# The logging plugin needs the lokicred-secret, which is built from the COS credentials
LOGGING_PLUGIN="${ENABLE_LOGGING_UIPLUGIN:-${have_cos}}"

die() { echo "ERROR: $*" >&2; exit 1; }

if [ "${LOGGING_PLUGIN}" = true ] && [ "${have_cos}" != true ]; then
    die "ENABLE_LOGGING_UIPLUGIN=true needs COS_STANDARD_KEY and COS_STANDARD_SECRET (or set ENABLE_LOGGING_UIPLUGIN=false)"
fi
[ "${LOGGING_PLUGIN}" = true ] || echo "Logging UI plugin is off (no COS credentials): its tests will not run"

bastion() { ssh "${SSH_OPTS[@]}" root@"${BASTION_IP}" "$@"; }

echo 'Creating coo_vars.yaml'
rm -rf ~/.ansible
ansible all -m setup -a 'gather_subset=!all'
cd "${WORKSPACE}/ocp4-playbooks-extras"

# ---------- variables ----------
VARS=coo_vars.yaml
cp examples/ocp_coo_vars.yaml "${VARS}"
setv() {   # setv key value: booleans stay unquoted, everything else is quoted; a missing key is appended
    local key="$1" val="$2" yaml esc
    if [ "${val}" = true ] || [ "${val}" = false ]; then yaml="${val}"; else yaml="\"${val//\"/\\\"}\""; fi
    esc=$(printf '%s' "${yaml}" | sed -e 's/[\\|&]/\\&/g')
    if grep -q "^${key}:" "${VARS}"; then
        sed -i "s|^${key}:.*\$|${key}: ${esc}|" "${VARS}"
    else
        echo "${key}: ${yaml}" >> "${VARS}"
    fi
}
setv coo_operator_deploy true
setv coo_cleanup false
setv coo_enable_global_secret "${COO_ENABLE_GLOBAL_SECRET:-false}"
setv coo_catalogsource_image "${COO_IMAGE}"
setv coo_channel "${COO_CHANNEL:-stable}"
setv enable_coo_stack true
setv enable_logging_uiplugin "${LOGGING_PLUGIN}"
setv enable_distributed_tracing_uiplugin "${ENABLE_DISTRIBUTED_TRACING_UIPLUGIN:-true}"
setv enable_troubleshootingpanel_uiplugin "${ENABLE_TROUBLESHOOTINGPANEL_UIPLUGIN:-true}"
setv enable_monitoring_uiplugin "${ENABLE_MONITORING_UIPLUGIN:-true}"
setv enable_perses_dashboard "${ENABLE_PERSES_DASHBOARD:-true}"
[ -z "${COO_CLUSTER_LOGGING_CHANNEL:-}" ] || setv coo_cluster_logging_channel "${COO_CLUSTER_LOGGING_CHANNEL}"
[ -z "${COO_LOKI_CHANNEL:-}" ] || setv coo_loki_channel "${COO_LOKI_CHANNEL}"
cat "${VARS}"

# ---------- inventory ----------
INV=coo_inventory
cp examples/inventory "${INV}"
sed -i "s|localhost|${BASTION_IP}|g" "${INV}"
sed -i 's/ansible_connection=local/ansible_connection=ssh/g' "${INV}"
sed -i "s|ssh|ssh ansible_ssh_private_key_file=${KEY}|g" "${INV}"
cat "${INV}"
cat ansible.cfg

# ---------- bastion preparation: kubeconfig, storage class, logging secret, python modules ----------
echo "Preparing the bastion"
{
    # Secrets are sent on stdin so they do not show up in a process list
    printf 'export LOGGING_PLUGIN=%q COS_ENDPOINT=%q COS_REGION=%q COS_BUCKET=%q\n' "${LOGGING_PLUGIN}" "${COS_ENDPOINT}" "${COS_REGION}" "${COS_BUCKET}"
    printf 'export COS_KEY=%q COS_SECRET=%q\n' "${COS_STANDARD_KEY:-}" "${COS_STANDARD_SECRET:-}"
    cat <<'EOF'
set -euo pipefail
[ -f /root/openstack-upi/auth/kubeconfig ] && export KUBECONFIG=${KUBECONFIG:-/root/openstack-upi/auth/kubeconfig}

# The role runs its k8s modules with KUBECONFIG=~/.kube/config
if [ ! -s "${HOME}/.kube/config" ]; then
    [ -n "${KUBECONFIG:-}" ] && [ -f "${KUBECONFIG}" ] || { echo "No kubeconfig found on the bastion"; exit 1; }
    mkdir -p "${HOME}/.kube" && cp "${KUBECONFIG}" "${HOME}/.kube/config"
fi

# Tempo, LokiStack and the tracing tests use the nfs-storage-provisioner class, and the role needs a default class
if ! oc get sc nfs-storage-provisioner >/dev/null 2>&1; then
    echo "StorageClass nfs-storage-provisioner not found (the cluster needs storage_type = nfs)"; exit 1
fi
if ! oc get sc -o jsonpath='{range .items[*]}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}' | grep -qx true; then
    echo "No default StorageClass, marking nfs-storage-provisioner as default"
    oc patch sc nfs-storage-provisioner -p '{"metadata":{"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'
fi

if [ "${LOGGING_PLUGIN}" = true ]; then
    oc get ns openshift-logging >/dev/null 2>&1 || oc create ns openshift-logging
    oc create secret generic lokicred-secret \
        --from-literal=endpoint="${COS_ENDPOINT}" \
        --from-literal=region="${COS_REGION}" \
        --from-literal=bucketnames="${COS_BUCKET}" \
        --from-literal=access_key_id="${COS_KEY}" \
        --from-literal=access_key_secret="${COS_SECRET}" \
        -n openshift-logging --dry-run=client -o yaml | oc apply -f -
fi

# The k8s modules of the playbook run on the bastion
python3 -m pip install --break-system-packages kubernetes openshift >/dev/null 2>&1 || python3 -m pip install kubernetes openshift
EOF
} | bastion bash -s || die "Preparing the bastion failed"

# The role uses {{ role_path }} for files it copies and runs on the bastion, so the playbooks must exist at the same path there
echo "Copying ocp4-playbooks-extras to the bastion"
tar -C "${WORKSPACE}" --exclude=.git -cf - ocp4-playbooks-extras \
    | bastion "mkdir -p '${WORKSPACE}' && tar -C '${WORKSPACE}' -xf -" || die "Copying the playbooks to the bastion failed"

python3 -m pip install --break-system-packages kubernetes openshift >/dev/null 2>&1 || python3 -m pip install kubernetes openshift || true
ansible-galaxy collection install kubernetes.core

# ---------- run ----------
ansible-playbook -i "${INV}" -e @"${VARS}" playbooks/ocp-coo.yml
rc=$?
echo "ocp-coo playbook exit code: ${rc}"

# The playbook writes the summary only when it gets as far as the tests. If it stopped earlier, leave a summary
# that says so, so the job reports a failure instead of "No e2e summary".
{
    printf 'export PLAYBOOK_RC=%q RESULTS_DIR=%q\n' "${rc}" "${RESULTS_DIR}"
    cat <<'EOF'
mkdir -p "${RESULTS_DIR}"
if [ "${PLAYBOOK_RC}" != 0 ] && [ ! -s "${RESULTS_DIR}/e2e-summary.txt" ]; then
    echo "failed: ocp-coo playbook (exit ${PLAYBOOK_RC})" > "${RESULTS_DIR}/e2e-output.txt"
    { cat "${RESULTS_DIR}/e2e-output.txt"; echo; echo "0 pass, 1 fail, 0 skip"; } > "${RESULTS_DIR}/e2e-summary.txt"
fi
EOF
} | bastion bash -s || echo "Writing the fallback results on the bastion failed"

exit "${rc}"
