#!/usr/bin/env bash
# Rook-Ceph RGW deployment on kind with loop-backed OSDs.
# Loop devices are partitioned (GPT) so their partitions appear as TYPE=part,
# which Rook v1.13+ accepts (it rejects raw loop TYPE=loop and nbd/rbd/drbd/zram).
#
# Modes:
#   bash deploy_fixed.sh                  # normal deploy/resume (non-destructive)
#   bash deploy_fixed.sh --reinstall      # clean Ceph/kind/loop state, then deploy fresh
#   bash deploy_fixed.sh --cleanup-only   # remove Ceph/kind/loop state and exit
#   bash deploy_fixed.sh --bootstrap      # install missing host prerequisites, then deploy
#
# IMPORTANT: --reinstall and --cleanup-only DELETE the Ceph data stored in
# /var/lib/rook-loop-disks. They are intended for detached/unknown/broken OSD lab rebuilds.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
CLUSTER_NAME="${CLUSTER_NAME:-rook-ceph}"
NAMESPACE="${NAMESPACE:-rook-ceph}"
DISK_DIR="${DISK_DIR:-/var/lib/rook-loop-disks}"
DISK_SIZE="${DISK_SIZE:-20G}"
EXPECTED_OSDS="${EXPECTED_OSDS:-3}"
RGW_PORT="${RGW_PORT:-7480}"
DASHBOARD_PORT="${DASHBOARD_PORT:-7000}"
S3_BUCKET="${S3_BUCKET:-packet-capture}"
ROOK_CHART_VERSION="${ROOK_CHART_VERSION:-1.21.2}"
KIND_VERSION="${KIND_VERSION:-v0.33.0}"
ROOK_TOOLBOX_URL="${ROOK_TOOLBOX_URL:-https://raw.githubusercontent.com/rook/rook/master/deploy/examples/toolbox.yaml}"
LOG_DIR="${LOG_DIR:-$SCRIPT_DIR/logs}"
mkdir -p "$LOG_DIR"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
if [ -n "${SUDO_USER:-}" ]; then
  export KUBECONFIG="/home/${SUDO_USER}/.kube/config"
fi
MODE="deploy"
BOOTSTRAP=false
for arg in "$@"; do
  case "$arg" in
    --reinstall)    MODE="reinstall" ;;
    --cleanup-only) MODE="cleanup" ;;
    --bootstrap)    BOOTSTRAP=true ;;
    -h|--help)
      sed -n '1,14p' "$0"
      exit 0
      ;;
    *) echo "ERROR: Unknown argument: $arg"; exit 2 ;;
  esac
done
RUN_LOG="$LOG_DIR/deploy_$(date +%Y%m%d_%H%M%S)_$$.log"
exec > >(tee -a "$RUN_LOG") 2>&1
printf 'Execution log: %s\n' "$RUN_LOG"

# Capture diagnostics even when the deployment exits early.
collect_diagnostics() {
  command -v kubectl >/dev/null 2>&1 || return 0
  kubectl --context "kind-${CLUSTER_NAME}" -n "$NAMESPACE" get pods -o wide > "$LOG_DIR/pods-latest.log" 2>&1 || true
  kubectl --context "kind-${CLUSTER_NAME}" -n "$NAMESPACE" get cephcluster -o yaml > "$LOG_DIR/cephcluster-latest.yaml" 2>&1 || true
  local pod
  while read -r pod; do
    [ -n "$pod" ] || continue
    kubectl --context "kind-${CLUSTER_NAME}" -n "$NAMESPACE" logs "$pod" --all-containers --prefix --tail=2500 \
      > "$LOG_DIR/${pod}.log" 2>&1 || true
  done < <(kubectl --context "kind-${CLUSTER_NAME}" -n "$NAMESPACE" get pods -o name 2>/dev/null \
    | sed 's#pod/##' | grep -E '^rook-ceph-(osd-prepare|osd-|mgr-|mon-|operator-)' || true)
}
on_exit() {
  local rc=$?
  trap - EXIT
  collect_diagnostics
  printf 'Deployment exit code: %s; execution log: %s\n' "$rc" "$RUN_LOG"
  exit "$rc"
}
trap on_exit EXIT

log()  { printf '%s\n' "==> $*"; }
warn() { printf '%s\n' "WARN: $*" >&2; }
die()  { printf '%s\n' "ERROR: $*" >&2; exit 1; }
require_file() { [ -f "$1" ] || die "Required file missing: $SCRIPT_DIR/$1"; }
wait_until() {
  local timeout="$1" interval="$2" desc="$3"; shift 3
  local elapsed=0
  while [ "$elapsed" -lt "$timeout" ]; do
    if "$@"; then return 0; fi
    printf '    Waiting for %s... (%ss/%ss)\n' "$desc" "$elapsed" "$timeout"
    sleep "$interval"
    elapsed=$((elapsed + interval))
  done
  return 1
}

install_prereqs() {
  log "Bootstrap: installing/checking host prerequisites"
  if ! command -v apt-get >/dev/null 2>&1; then
    die "--bootstrap currently supports Ubuntu/Debian hosts with apt-get."
  fi
  sudo apt-get update
  sudo apt-get install -y ca-certificates curl gnupg util-linux gdisk awscli tcpdump python3-venv python3-pip
  if ! command -v docker >/dev/null 2>&1; then
    log "Installing Docker CE"
    sudo install -m 0755 -d /etc/apt/keyrings
    sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    sudo chmod a+r /etc/apt/keyrings/docker.asc
    sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<DOCKER_EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
DOCKER_EOF
    sudo apt-get update
    sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    sudo systemctl enable --now docker
    sudo usermod -aG docker "${SUDO_USER:-$USER}" || true
    warn "Docker group membership may require logout/login if docker is not usable without sudo."
  fi
  if ! command -v kind >/dev/null 2>&1; then
    log "Installing kind ${KIND_VERSION}"
    local arch; arch="$(dpkg --print-architecture)"
    [ "$arch" = "amd64" ] || die "Automatic kind install currently expects amd64; found $arch"
    curl -fsSL -o /tmp/kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-amd64"
    chmod +x /tmp/kind
    sudo mv /tmp/kind /usr/local/bin/kind
  fi
}

stop_port_forwards() {
  log "Stopping stale Ceph port-forward processes"
  pkill -f "kubectl -n ${NAMESPACE} port-forward .*${RGW_PORT}"   2>/dev/null || true
  pkill -f "kubectl -n ${NAMESPACE} port-forward .*${DASHBOARD_PORT}" 2>/dev/null || true
  sleep 1
}

# ---------------------------------------------------------------------------
# Loop device helpers
# LOOP_DEVS[i]  = /dev/loopN  (the raw loop device)
# LOOP_PARTS[i] = /dev/loopNp1 (the partition — TYPE=part, accepted by Rook)
# ---------------------------------------------------------------------------
LOOP_DEVS=()
LOOP_PARTS=()

# kind-config.yaml bind-mounts the host /dev into the kind nodes, so any device
# node created inside a node is really created on the host. Stale /dev/loopNp1
# nodes left from a previous run keep old major:minor numbers and point at the
# wrong partition (or nothing) after loop/partition numbers change. Make each
# partition node match what the kernel reports in /sys.
sync_part_node() {
  local part="$1" name sysdev cur
  name="$(basename "$part")"
  sysdev="$(cat "/sys/class/block/${name}/dev" 2>/dev/null || true)"
  if [ -z "$sysdev" ]; then
    # Kernel has no such partition: drop any stale node so checks fail clearly.
    [ -e "$part" ] && sudo rm -f "$part"
    return 0
  fi
  cur=""
  if [ -b "$part" ]; then
    cur="$(printf '%d:%d' "0x$(stat -c '%t' "$part")" "0x$(stat -c '%T' "$part")")"
  fi
  if [ "$cur" != "$sysdev" ]; then
    echo "    Fixing stale device node $part (${cur:-missing} -> $sysdev)"
    sudo rm -f "$part"
    sudo mknod -m 0660 "$part" b "${sysdev%%:*}" "${sysdev##*:}"
    sudo chown root:disk "$part" 2>/dev/null || true
  fi
}

attach_loops() {
  log "Attaching loop devices and ensuring GPT partitions"
  LOOP_DEVS=()
  LOOP_PARTS=()
  local idx=0
  for node in worker-1 worker-2 worker-3; do
    local file="$DISK_DIR/${node}.img"
    # Re-use an existing attachment (idempotent on resume).
    local dev
    dev="$(sudo losetup -j "$file" 2>/dev/null | awk -F: '{print $1}' | head -1)"
    if [ -z "$dev" ]; then
      dev="$(sudo losetup --find --show --partscan "$file")"
    else
      # Ensure partition scanning is active on an already-attached device.
      sudo partprobe "$dev" 2>/dev/null || true
    fi
    local part="${dev}p1"
    sync_part_node "$part"
    LOOP_DEVS[$idx]="$dev"
    LOOP_PARTS[$idx]="$part"
    echo "    $node -> $dev  (partition: $part)"
    idx=$((idx + 1))
  done
  sleep 1
  for dev in "${LOOP_DEVS[@]}"; do
    local size
    size="$(sudo blockdev --getsize64 "$dev" 2>/dev/null || echo 0)"
    [ "$size" -gt 0 ] || die "$dev has zero size after attach"
  done
}

partition_loops() {
  log "Writing GPT partition tables on loop devices (fresh cluster only)"
  for dev in "${LOOP_DEVS[@]}"; do
    sudo sgdisk --zap-all "$dev" 2>/dev/null || true
    # Single partition spanning the full disk; type 8300 = Linux filesystem.
    sudo sgdisk -n 1:0:0 -t 1:8300 "$dev"
    sudo partprobe "$dev" 2>/dev/null || sudo kpartx -u "$dev" 2>/dev/null || true
  done
  sudo udevadm settle 2>/dev/null || true
  sleep 2
  # Verify partitions appeared (after replacing any stale device nodes).
  for part in "${LOOP_PARTS[@]}"; do
    sync_part_node "$part"
    [ -b "$part" ] || die "Partition $part did not appear after partprobe"
    local psize
    psize="$(sudo blockdev --getsize64 "$part" 2>/dev/null || echo 0)"
    [ "$psize" -gt 0 ] || die "$part has zero size"
    echo "    $part  ($(( psize / 1024 / 1024 / 1024 )) GiB)"
  done
  # Remove any old BlueStore signatures inside the partitions. Newer Ceph keeps
  # backup labels at 1/10/100 GiB, so zeroing only the start is not enough;
  # leftovers make ceph-volume skip the OSD as "belonging to a different ceph cluster".
  local gib=$((1024 * 1024 * 1024))
  for part in "${LOOP_PARTS[@]}"; do
    sudo wipefs -a "$part" >/dev/null 2>&1 || true
    local psize; psize="$(sudo blockdev --getsize64 "$part")"
    sudo dd if=/dev/zero of="$part" bs=1M count=100 oflag=direct status=none
    for off in 1 10 100 1000; do
      [ $((off * gib + 1024 * 1024)) -le "$psize" ] || continue
      sudo dd if=/dev/zero of="$part" bs=1M count=1 seek=$((off * 1024)) oflag=direct status=none
    done
  done
}

detach_loops() {
  log "Detaching loop devices for $DISK_DIR images"
  for node in worker-1 worker-2 worker-3; do
    local file="$DISK_DIR/${node}.img"
    local dev
    dev="$(sudo losetup -j "$file" 2>/dev/null | awk -F: '{print $1}' | head -1)"
    if [ -n "$dev" ]; then
      sudo losetup -d "$dev" 2>/dev/null || true
      echo "    Detached $dev"
    fi
  done
  sleep 1
  # Drop leftover loop partition nodes the kernel no longer knows about.
  local p
  for p in /dev/loop*p*; do
    [ -e "$p" ] || continue
    [ -e "/sys/class/block/$(basename "$p")" ] || { sudo rm -f "$p"; echo "    Removed stale $p"; }
  done
}

cleanup_ceph_lab() {
  log "Cleaning existing Ceph/kind lab state"
  stop_port_forwards
  if command -v kind >/dev/null 2>&1 && kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    kind delete cluster --name "$CLUSTER_NAME" || true
  fi
  if command -v docker >/dev/null 2>&1; then
    docker ps -a --format '{{.Names}}' 2>/dev/null \
      | grep -E "^${CLUSTER_NAME}-(control-plane|worker|worker2|worker3)$" \
      | xargs -r docker rm -f >/dev/null 2>&1 || true
  fi
  detach_loops
  log "Removing old loop backing images from ${DISK_DIR}"
  sudo rm -rf "$DISK_DIR"
  if command -v kubectl >/dev/null 2>&1; then
    kubectl config delete-context "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || true
    kubectl config delete-cluster  "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || true
    kubectl config delete-user     "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || true
  fi
  if command -v docker >/dev/null 2>&1; then
    docker network rm kind >/dev/null 2>&1 || true
  fi
  log "Ceph lab cleanup completed"
}

cluster_is_healthy() {
  kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME" || return 1
  kubectl cluster-info --context "kind-${CLUSTER_NAME}" >/dev/null 2>&1 || return 1
  local health
  health="$(kubectl -n "$NAMESPACE" get cephcluster "$CLUSTER_NAME" -o jsonpath='{.status.ceph.health}' 2>/dev/null || true)"
  [ "$health" = "HEALTH_OK" ] || return 1
  if kubectl -n "$NAMESPACE" get deploy rook-ceph-tools >/dev/null 2>&1; then
    local osd_up osd_in
    osd_up="$(kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph osd stat -f json 2>/dev/null \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("num_up_osds",0))' 2>/dev/null || echo 0)"
    osd_in="$(kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph osd stat -f json 2>/dev/null \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("num_in_osds",0))' 2>/dev/null || echo 0)"
    [ "$osd_up" -ge "$EXPECTED_OSDS" ] && [ "$osd_in" -ge "$EXPECTED_OSDS" ] || return 1
  fi
  return 0
}

# ---- prerequisites --------------------------------------------------------
if $BOOTSTRAP; then install_prereqs; fi
for f in kind-config.yaml operator-values.yaml cluster-values.yaml \
          dashboard-loadbalancer.yaml object-store-user.yaml; do
  require_file "$f"
done

log "[0/10] Sanity checks"
for cmd in kind helm kubectl docker losetup sgdisk partprobe wipefs base64 curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found. Install it or rerun with --bootstrap."
done
docker info >/dev/null 2>&1 || die "Docker daemon is not reachable by user $USER"

if [ "$MODE" = "cleanup" ]; then
  cleanup_ceph_lab
  exit 0
fi
if [ "$MODE" = "reinstall" ]; then
  warn "REINSTALL MODE: existing Ceph data in ${DISK_DIR} will be deleted."
  cleanup_ceph_lab
elif kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  if cluster_is_healthy; then
    log "Existing cluster healthy; preserving OSD data."
  else
    warn "Existing cluster not HEALTH_OK; proceeding with NON-DESTRUCTIVE reconciliation."
  fi
fi

log "[1/10] Preparing loop backing images"
sudo mkdir -p "$DISK_DIR"
for node in worker-1 worker-2 worker-3; do
  file="$DISK_DIR/${node}.img"
  if [ ! -f "$file" ]; then
    if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
      die "Existing cluster is missing backing image $file; refusing to create a blank replacement"
    fi
    echo "    Creating $file ($DISK_SIZE sparse)"
    sudo truncate -s "$DISK_SIZE" "$file"
  else
    echo "    Preserving existing $file"
  fi
done

log "[2/10] Starting kind cluster '${CLUSTER_NAME}'"
FRESH_CLUSTER=false
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "    Cluster already exists; skipping creation."
else
  kind create cluster --name "$CLUSTER_NAME" --config kind-config.yaml \
    || die "Failed to create kind cluster '${CLUSTER_NAME}'"
  FRESH_CLUSTER=true
fi
kind export kubeconfig --name "$CLUSTER_NAME" || die "Failed to export kubeconfig"
kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null
log "Waiting for all kind nodes to become Ready"
kubectl wait --for=condition=Ready nodes --all --timeout=300s \
  || { kubectl get nodes -o wide; die "Not all kind nodes became Ready"; }

log "[3/10] Attaching loop devices and partitioning"
attach_loops   # preserves existing attachments; populates LOOP_DEVS[0..2] and LOOP_PARTS[0..2]

if $FRESH_CLUSTER; then
  log "Fresh cluster: wiping and partitioning loop devices"
  for dev in "${LOOP_DEVS[@]}"; do
    sudo wipefs -a "$dev" || true
    sudo dd if=/dev/zero of="$dev" bs=1M count=10 status=none
  done
  partition_loops
else
  # On resume, partitions should already exist; verify they're still there.
  for part in "${LOOP_PARTS[@]}"; do
    [ -b "$part" ] || die "Missing $part on existing cluster; refusing to repartition disks automatically"
  done
fi

# Inject the PARTITION (not the raw loop) into each worker container.
declare -A NODE_CTR=(
  [worker-1]="${CLUSTER_NAME}-worker"
  [worker-2]="${CLUSTER_NAME}-worker2"
  [worker-3]="${CLUSTER_NAME}-worker3"
)
node_idx=0
for node in worker-1 worker-2 worker-3; do
  ctr="${NODE_CTR[$node]}"
  dev="${LOOP_DEVS[$node_idx]}"      # e.g. /dev/loop0
  part="${LOOP_PARTS[$node_idx]}"    # e.g. /dev/loop0p1
  loop_num="${dev##/dev/loop}"       # e.g. 0

  docker inspect "$ctr" >/dev/null 2>&1 || die "kind container missing: $ctr"

  # The host /dev is bind-mounted into the kind node (kind-config.yaml), so the
  # node already sees the correct nodes. Do NOT rm/mknod inside the container:
  # that writes onto the host /dev and leaves stale nodes for the next run.
  host_part="$(printf '%d:%d' "0x$(stat -c '%t' "$part")" "0x$(stat -c '%T' "$part")")"
  ctr_part=""
  if read -r c_maj c_min < <(docker exec "$ctr" stat -c '%t %T' "$part" 2>/dev/null); then
    ctr_part="$(printf '%d:%d' "0x$c_maj" "0x$c_min")"
  fi
  [ "$ctr_part" = "$host_part" ] \
    || die "$ctr sees $part as '${ctr_part:-missing}', host has $host_part. Check /dev mount in kind-config.yaml"

  echo "    $node -> raw: /dev/loop${loop_num}  part: /dev/loop${loop_num}p1 ($host_part)"
  node_idx=$((node_idx + 1))
done

log "[4/10] Installing/upgrading Rook operator"
# Chart v1.21.2 uses operatorConfig for rook-ceph-operator-config ConfigMap.
# Use --set on every Helm invocation to keep the setting persistent.
OPERATOR_HELM_ARGS=(--set-string 'operatorConfig.ROOK_CEPH_ALLOW_LOOP_DEVICES=true')
helm repo add rook-release https://charts.rook.io/release >/dev/null 2>&1 || true
helm repo update rook-release
kubectl create namespace "$NAMESPACE" >/dev/null 2>&1 || true
if helm status rook-ceph -n "$NAMESPACE" >/dev/null 2>&1; then
  helm upgrade rook-ceph rook-release/rook-ceph -n "$NAMESPACE" --version "$ROOK_CHART_VERSION" -f operator-values.yaml "${OPERATOR_HELM_ARGS[@]}"
else
  helm install rook-ceph rook-release/rook-ceph -n "$NAMESPACE" --version "$ROOK_CHART_VERSION" -f operator-values.yaml "${OPERATOR_HELM_ARGS[@]}"
fi
kubectl -n "$NAMESPACE" rollout status deploy/rook-ceph-operator --timeout=540s \
  || { kubectl -n "$NAMESPACE" get pods -o wide; die "Rook operator rollout failed"; }

# Apply the live ConfigMap fix as well, because an existing operator may have
# been started with ROOK_CEPH_ALLOW_LOOP_DEVICES=false.
if kubectl -n "$NAMESPACE" get configmap rook-ceph-operator-config >/dev/null 2>&1; then
  current_loop="$(kubectl -n "$NAMESPACE" get configmap rook-ceph-operator-config -o jsonpath='{.data.ROOK_CEPH_ALLOW_LOOP_DEVICES}')"
  if [ "$current_loop" != true ]; then
    kubectl -n "$NAMESPACE" patch configmap rook-ceph-operator-config --type merge \
      -p '{"data":{"ROOK_CEPH_ALLOW_LOOP_DEVICES":"true"}}'
    kubectl -n "$NAMESPACE" rollout restart deployment/rook-ceph-operator
    kubectl -n "$NAMESPACE" rollout status deployment/rook-ceph-operator --timeout=300s
  fi
fi
actual_loop="$(kubectl -n "$NAMESPACE" get configmap rook-ceph-operator-config -o jsonpath='{.data.ROOK_CEPH_ALLOW_LOOP_DEVICES}' 2>/dev/null || true)"
[ "$actual_loop" = true ] || die "Loop support not enabled in operator ConfigMap (value=$actual_loop)"
log "Loop-device discovery enabled: $actual_loop"

log "[5/10] Installing/upgrading Ceph cluster"
# Patch cluster-values.yaml with the actual partition paths assigned by losetup.
python3 - "$SCRIPT_DIR/cluster-values.yaml" \
    "${LOOP_PARTS[0]}" "${LOOP_PARTS[1]}" "${LOOP_PARTS[2]}" <<'PYEOF'
import sys, re
path, p0, p1, p2 = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
with open(path) as f:
    txt = f.read()
devs = [p0, p1, p2]
def replacer(m, idx=[0]):
    rep = f'          - name: "{devs[idx[0]]}"\n'
    idx[0] += 1
    return rep
matches = re.findall(r'[ \t]*- name: "/dev/[^\n"]+"\n', txt)
if len(matches) != 3:
    raise SystemExit(f'Expected exactly 3 device entries; found {len(matches)}. Not editing {path}.')
txt = re.sub(r'[ \t]*- name: "/dev/[^\n"]+"\n', replacer, txt)
with open(path, 'w') as f:
    f.write(txt)
print(f"  cluster-values.yaml patched: {p0}, {p1}, {p2}")
PYEOF

if helm status rook-ceph-cluster -n "$NAMESPACE" >/dev/null 2>&1; then
  helm upgrade rook-ceph-cluster rook-release/rook-ceph-cluster -n "$NAMESPACE" --version "$ROOK_CHART_VERSION" -f cluster-values.yaml
else
  helm install rook-ceph-cluster rook-release/rook-ceph-cluster -n "$NAMESPACE" --version "$ROOK_CHART_VERSION" -f cluster-values.yaml
fi

log "Waiting for MON pods to be created"
wait_until 600 10 "MON pods to appear" bash -c \
  "[ \"$(kubectl -n '$NAMESPACE' get pods -l app=rook-ceph-mon --no-headers 2>/dev/null | wc -l)\" -ge 1 ]" \
  || { kubectl -n "$NAMESPACE" get pods -o wide; die "MON pods never appeared"; }
log "Waiting for MON pods to be Ready"
kubectl -n "$NAMESPACE" wait --for=condition=Ready pod -l app=rook-ceph-mon --timeout=600s \
  || { kubectl -n "$NAMESPACE" get pods -o wide; die "MON pods did not become Ready"; }

log "Waiting for OSD prepare jobs to appear"
wait_until 300 10 "${EXPECTED_OSDS} OSD prepare jobs" bash -c \
  "[ \"\$(kubectl -n '$NAMESPACE' get jobs -l app=rook-ceph-osd-prepare --no-headers 2>/dev/null | wc -l)\" -ge '$EXPECTED_OSDS' ]" \
  || { kubectl -n "$NAMESPACE" get jobs; die "Expected OSD prepare jobs did not appear"; }

log "Waiting for OSD prepare jobs to complete"
wait_until 600 10 "${EXPECTED_OSDS} completed OSD prepare jobs" bash -c \
  "[ \"\$(kubectl -n '$NAMESPACE' get jobs -l app=rook-ceph-osd-prepare \
       -o jsonpath='{range .items[*]}{.status.succeeded}{\"\n\"}{end}' 2>/dev/null \
       | grep -c '^1$' || true)\" -ge '$EXPECTED_OSDS' ]" \
  || { kubectl -n "$NAMESPACE" get jobs -l app=rook-ceph-osd-prepare; die "OSD prepare jobs did not complete"; }

log "Waiting for ${EXPECTED_OSDS} OSD pods to be Ready"
wait_until 600 10 "${EXPECTED_OSDS} ready OSD pods" bash -c \
  "[ \"\$(kubectl -n '$NAMESPACE' get pods -l app=rook-ceph-osd \
       --field-selector=status.phase=Running --no-headers 2>/dev/null \
       | grep -c '2/2' || true)\" -ge '$EXPECTED_OSDS' ]" \
  || { kubectl -n "$NAMESPACE" get pods -l app=rook-ceph-osd -o wide; die "OSDs did not become Ready"; }

log "[6/10] Deploying toolbox and validating CRUSH/OSDs"
kubectl apply -f "$ROOK_TOOLBOX_URL"
kubectl -n "$NAMESPACE" rollout status deploy/rook-ceph-tools --timeout=300s \
  || die "Ceph toolbox did not become Ready"
log "Checking CRUSH placement (no automatic OSD reassignment)"
kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph osd tree || true
log "Preserving existing pool replication/min_size and CSI authentication."
kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph osd tree || true

log "[7/10] Applying dashboard service and waiting for HEALTH_OK"
kubectl apply -f dashboard-loadbalancer.yaml
health="unknown"
for _ in $(seq 1 60); do
  health="$(kubectl -n "$NAMESPACE" get cephcluster "$CLUSTER_NAME" \
    -o jsonpath='{.status.ceph.health}' 2>/dev/null || echo unknown)"
  echo "    Health: $health"
  [ "$health" = "HEALTH_OK" ] && break
  sleep 10
done
if [ "$health" != "HEALTH_OK" ]; then
  kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph -s || true
  die "Ceph did not reach HEALTH_OK"
fi
osd_stat="$(kubectl -n "$NAMESPACE" exec deploy/rook-ceph-tools -- ceph osd stat)"
echo "    $osd_stat"

log "[8/10] Waiting for RGW/ObjectStore and creating S3 user"
wait_until 600 10 "RGW service" kubectl -n "$NAMESPACE" get svc rook-ceph-rgw-rgw-store >/dev/null \
  || die "RGW service was not created"
kubectl apply -f object-store-user.yaml
SECRET_NAME="rook-ceph-object-user-rgw-store-s3-user"
ACCESS_KEY=""; SECRET_KEY=""
for _ in $(seq 1 60); do
  if kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" >/dev/null 2>&1; then
    ACCESS_KEY="$(kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" \
      -o jsonpath='{.data.AccessKey}' | base64 -d 2>/dev/null || true)"
    SECRET_KEY="$(kubectl -n "$NAMESPACE" get secret "$SECRET_NAME" \
      -o jsonpath='{.data.SecretKey}' | base64 -d 2>/dev/null || true)"
    [ -n "$ACCESS_KEY" ] && [ -n "$SECRET_KEY" ] && break
  fi
  sleep 2
done
[ -n "$ACCESS_KEY" ] && [ -n "$SECRET_KEY" ] || die "S3 credentials were not created"
cat > .env <<ENV_EOF
CEPH_RGW_HOST=localhost
RGW_ACCESS_KEY=${ACCESS_KEY}
RGW_SECRET_KEY=${SECRET_KEY}
RGW_REGION=us-east-1
RGW_PORT=${RGW_PORT}
CEPH_BUCKET=${S3_BUCKET}
ENV_EOF
chmod 600 .env

log "[9/10] Starting RGW and dashboard port-forwards"
stop_port_forwards
nohup kubectl -n "$NAMESPACE" port-forward svc/rook-ceph-rgw-rgw-store \
  "${RGW_PORT}:80" --address 0.0.0.0 >"$LOG_DIR/rgw-port-forward.log" 2>&1 &
RGW_PID=$!
MGR_POD="$(kubectl -n "$NAMESPACE" get pod -l app=rook-ceph-mgr,mgr_role=active \
  -o jsonpath='{.items[0].metadata.name}')"
[ -n "$MGR_POD" ] || die "Could not resolve active Ceph mgr pod"
nohup kubectl -n "$NAMESPACE" port-forward "pod/${MGR_POD}" \
  "${DASHBOARD_PORT}:8443" --address 0.0.0.0 >"$LOG_DIR/dashboard-port-forward.log" 2>&1 &
DASHBOARD_PID=$!
sleep 3
kill -0 "$RGW_PID"       2>/dev/null || { cat "$LOG_DIR/rgw-port-forward.log";       die "RGW port-forward failed"; }
kill -0 "$DASHBOARD_PID" 2>/dev/null || { cat "$LOG_DIR/dashboard-port-forward.log"; die "Dashboard port-forward failed"; }
curl -fsSI  "http://127.0.0.1:${RGW_PORT}"      >/dev/null || die "RGW endpoint did not answer on localhost:${RGW_PORT}"
curl -kfsSI "https://127.0.0.1:${DASHBOARD_PORT}/" >/dev/null || die "Dashboard did not answer on localhost:${DASHBOARD_PORT}"

log "[10/10] Creating/verifying S3 bucket '${S3_BUCKET}'"
if ! command -v aws >/dev/null 2>&1; then
  warn "aws CLI not installed; skipping bucket creation. Install with: sudo apt install -y awscli"
else
  export AWS_ACCESS_KEY_ID="$ACCESS_KEY"
  export AWS_SECRET_ACCESS_KEY="$SECRET_KEY"
  export AWS_DEFAULT_REGION="us-east-1"
  if aws --endpoint-url "http://127.0.0.1:${RGW_PORT}" s3 ls "s3://${S3_BUCKET}" >/dev/null 2>&1; then
    echo "    Bucket ${S3_BUCKET} already exists."
  else
    aws --endpoint-url "http://127.0.0.1:${RGW_PORT}" s3 mb "s3://${S3_BUCKET}"
  fi
fi

# Custom Flask Ceph dashboard: install dependencies and run only when its app exists.
if [ -f "$SCRIPT_DIR/ceph_dashboard/app.py" ]; then
  log "[extra] Preparing custom Flask dashboard"
  DASH_DIR="$SCRIPT_DIR/ceph_dashboard"
  if ! "$DASH_DIR/myenv/bin/python" -c 'import boto3, flask, flask_cors, dotenv' >/dev/null 2>&1; then
    python3 -m venv "$DASH_DIR/myenv" || warn "venv unavailable; install python3-venv"
    if [ -x "$DASH_DIR/myenv/bin/python" ]; then
      "$DASH_DIR/myenv/bin/python" -m pip install --disable-pip-version-check \
        --timeout 60 --retries 4 boto3 flask flask-cors python-dotenv \
        || warn "Flask dashboard dependencies could not be installed"
    fi
  fi
  # Preserve any existing dashboard .env and do not overwrite user settings.
  if [ ! -f "$DASH_DIR/.env" ]; then
    (umask 077; cat > "$DASH_DIR/.env" <<DASH_ENV
S3_ENDPOINT_URL=http://127.0.0.1:${RGW_PORT}
S3_ACCESS_KEY=${ACCESS_KEY}
S3_SECRET_KEY=${SECRET_KEY}
S3_BUCKET=${S3_BUCKET}
AWS_ACCESS_KEY_ID=${ACCESS_KEY}
AWS_SECRET_ACCESS_KEY=${SECRET_KEY}
AWS_DEFAULT_REGION=us-east-1
DASH_ENV
    )
  fi
  if [ -x "$DASH_DIR/myenv/bin/python" ] && "$DASH_DIR/myenv/bin/python" -c 'import boto3, flask, flask_cors, dotenv' >/dev/null 2>&1; then
    if ! curl -fsS http://127.0.0.1:5000/ >/dev/null 2>&1; then
      (cd "$DASH_DIR" && nohup env FLASK_DEBUG=0 "$DASH_DIR/myenv/bin/python" app.py \
        > "$LOG_DIR/custom-dashboard.log" 2>&1 < /dev/null &)
    fi
    log "Custom dashboard launched/available; check http://127.0.0.1:5000 and logs/custom-dashboard.log"
  fi
fi

HOST_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
DASH_PASS="$(kubectl -n "$NAMESPACE" get secret rook-ceph-dashboard-password \
  -o jsonpath='{.data.password}' | base64 -d)"
echo
echo "======================================================"
echo " Ceph cluster is ready"
echo "======================================================"
echo "Ceph health:        ${health}"
echo "Dashboard URL:      https://${HOST_IP:-127.0.0.1}:${DASHBOARD_PORT}"
echo "Dashboard user:     admin"
echo "Dashboard password: stored in Kubernetes secret rook-ceph-dashboard-password"
echo "RGW S3 endpoint:    http://${HOST_IP:-127.0.0.1}:${RGW_PORT}"
echo "S3 bucket:          ${S3_BUCKET}"
echo "Environment file:   ${SCRIPT_DIR}/.env"
echo "Port-forward logs:  ${LOG_DIR}/"
echo
echo "Admin checks:"
echo "  kubectl -n ${NAMESPACE} exec deploy/rook-ceph-tools -- ceph -s"
echo "  kubectl -n ${NAMESPACE} exec deploy/rook-ceph-tools -- ceph osd tree"
echo "  kubectl -n ${NAMESPACE} get pods -o wide"
echo "  aws --endpoint-url http://127.0.0.1:${RGW_PORT} s3 ls"

