#!/bin/bash
# portforward-dev.sh — port-forward toàn bộ UI dev lên localhost Windows
# Dùng khi Docker Desktop NodePort không accessible từ browser Windows
# Chạy: bash portforward-dev.sh
# Dừng: Ctrl+C hoặc bash portforward-dev.sh --stop

set -euo pipefail
PIDFILE="/tmp/portforward-dev.pids"
CTX="--context=docker-desktop"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${GREEN}[PF]${NC} $*"; }
die()  { echo -e "${RED}[ERR]${NC} $*"; exit 1; }

stop_all() {
  if [[ -f "$PIDFILE" ]]; then
    echo -e "${RED}Stopping port-forwards...${NC}"
    while read -r pid; do
      kill "$pid" 2>/dev/null && echo "  killed $pid" || true
    done < "$PIDFILE"
    rm -f "$PIDFILE"
    echo "Done."
  else
    echo "No active port-forwards found."
  fi
  exit 0
}

[[ "${1:-}" == "--stop" ]] && stop_all

command -v kubectl &>/dev/null || die "kubectl not found"
kubectl $CTX cluster-info &>/dev/null || die "Cannot reach docker-desktop cluster"

# Kill stale pids
[[ -f "$PIDFILE" ]] && stop_all 2>/dev/null || true
> "$PIDFILE"

pf() {
  local label=$1 ns=$2 svc=$3 local_port=$4 remote_port=$5
  kubectl $CTX port-forward svc/"$svc" "${local_port}:${remote_port}" \
    -n "$ns" --address 0.0.0.0 >/dev/null 2>&1 &
  echo $! >> "$PIDFILE"
  info "$(printf '%-18s' "$label") localhost:${local_port}"
}

echo ""
echo -e "${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}║  Port-forwarding dev services → localhost            ║${NC}"
echo -e "${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
echo ""

pf "Airflow UI"     bnctl-airflow-development-ns   airflow-api-server  31080  8080
pf "MinIO Console"  bnctl-minio-development-ns      minio-console       31001  9001
pf "MinIO API"      bnctl-minio-development-ns      minio               31002  9000
pf "Dremio UI"      bnctl-dremio-development-ns     dremio              31047  9047
pf "Dremio JDBC"    bnctl-dremio-development-ns     dremio              31100  31010
pf "Jenkins UI"     bnctl-jenkins-development-ns    jenkins             31006  8080
pf "Kafka UI"       bnctl-kafka-development-ns      kafka-ui            31005  8080
pf "PostgreSQL"     bnctl-postgres-development-ns   cluster-postgresql  31432  5432

echo ""
echo "  Dừng:  bash portforward-dev.sh --stop  hoặc Ctrl+C"
echo ""

# Giữ script chạy — kill tất cả khi Ctrl+C
trap stop_all INT TERM
wait
