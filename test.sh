#!/bin/bash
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
on_exit() {
  local rc=$?
  trap - EXIT
  #collect_diagnostics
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
