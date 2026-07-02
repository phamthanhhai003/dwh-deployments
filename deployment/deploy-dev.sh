#!/bin/bash
# deploy-dev.sh — non-interactive dev deploy cho Docker Desktop Kubernetes
# Credentials cố định: phamthanhhai003 (mọi service), MSSQL: Admin@123456 (Windows host)
# Chạy: bash deploy-dev.sh [--skip-secrets] [--skip-init-db]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKIP_SECRETS=false
SKIP_INIT_DB=false
for arg in "$@"; do
  [[ "$arg" == "--skip-secrets" ]] && SKIP_SECRETS=true
  [[ "$arg" == "--skip-init-db" ]] && SKIP_INIT_DB=true
done

# ── Credentials (dev only) ──────────────────────────────────────────────────
DEV_PASS="phamthanhhai003"
MINIO_USER="minioadmin"
PG_HOST="cluster-postgresql.bnctl-postgres-development-ns"
FERNET_KEY=$(python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())" 2>/dev/null \
  || openssl rand -base64 32)
API_SECRET=$(openssl rand -base64 32)
JWT_SECRET=$(openssl rand -base64 32)

# ── Tools ───────────────────────────────────────────────────────────────────
KUBECTL="kubectl --context=docker-desktop"
HELM="${HELM:-$(command -v helm 2>/dev/null || echo "$HOME/.local/bin/helm")}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()  { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step() { echo -e "\n${CYAN}==> $*${NC}"; }

# ── Pre-flight ───────────────────────────────────────────────────────────────
command -v kubectl &>/dev/null || die "kubectl not found"
[[ -x "$HELM" ]] || die "helm not found at $HELM — set HELM env or install to ~/.local/bin/helm"
$KUBECTL cluster-info &>/dev/null || die "kubectl cannot reach docker-desktop cluster"
info "Context: $($KUBECTL config current-context)"

# ── Namespaces ───────────────────────────────────────────────────────────────
info "Creating namespaces..."
for ns in \
  bnctl-airflow-development-ns \
  bnctl-minio-development-ns \
  bnctl-dremio-development-ns \
  bnctl-kafka-development-ns \
  bnctl-hive-development-ns \
  bnctl-spark2-development-ns \
  bnctl-jenkins-development-ns \
  bnctl-postgres-development-ns \
  bnctl-redis-development-ns \
  spark-operator; do
  $KUBECTL create namespace "$ns" --dry-run=client -o yaml | $KUBECTL apply -f - >/dev/null
done

# ── Helm repos ───────────────────────────────────────────────────────────────
info "Adding/updating Helm repos..."
$HELM repo add apache-airflow  https://airflow.apache.org                  2>/dev/null || true
$HELM repo add minio           https://charts.min.io                       2>/dev/null || true
$HELM repo add bitnami         https://charts.bitnami.com/bitnami          2>/dev/null || true
$HELM repo add strimzi         https://strimzi.io/charts                   2>/dev/null || true
$HELM repo add jenkins         https://charts.jenkins.io                   2>/dev/null || true
$HELM repo add spark-operator  https://kubeflow.github.io/spark-operator   2>/dev/null || true
$HELM repo update >/dev/null

# ── Helpers ───────────────────────────────────────────────────────────────────
apply_secret() {
  local ns=$1 name=$2; shift 2
  $KUBECTL create secret generic "$name" "$@" \
    -n "$ns" --dry-run=client -o yaml | $KUBECTL apply -f - >/dev/null \
    && info "  ✓ secret/$name → $ns" \
    || warn "  ✗ secret/$name FAILED"
}

helm_deploy() {
  local release=$1 chart=$2 version=$3 values=$4 ns=$5
  if $HELM status "$release" -n "$ns" &>/dev/null; then
    info "Upgrading $release..."
    $HELM upgrade "$release" "$chart" --version "$version" -f "$values" -n "$ns"
  else
    info "Installing $release..."
    $HELM install "$release" "$chart" --version "$version" -f "$values" -n "$ns"
  fi
}

wait_deploy() {
  local name=$1 ns=$2 timeout=${3:-180s}
  info "Waiting for deployment/$name in $ns..."
  $KUBECTL rollout status deployment/"$name" -n "$ns" --timeout="$timeout" || \
    warn "Timeout waiting for $name — continuing"
}

wait_sts() {
  local name=$1 ns=$2 timeout=${3:-180s}
  info "Waiting for statefulset/$name in $ns..."
  $KUBECTL rollout status statefulset/"$name" -n "$ns" --timeout="$timeout" || \
    warn "Timeout waiting for $name — continuing"
}

# ── Secrets ────────────────────────────────────────────────────────────────────
if [[ "$SKIP_SECRETS" == "false" ]]; then
  info "Applying dev secrets (password: $DEV_PASS)..."

  apply_secret bnctl-minio-development-ns minio \
    --from-literal=rootUser="$MINIO_USER" \
    --from-literal=rootPassword="$DEV_PASS"

  apply_secret bnctl-postgres-development-ns cluster-postgresql \
    --from-literal=postgres-password="$DEV_PASS" \
    --from-literal=password="$DEV_PASS"

  apply_secret bnctl-redis-development-ns redis-ha \
    --from-literal=redis-password="$DEV_PASS"

  apply_secret bnctl-airflow-development-ns airflow-fernet-key \
    --from-literal=fernet-key="$FERNET_KEY"

  apply_secret bnctl-airflow-development-ns airflow-api-secret-key \
    --from-literal=api-secret-key="$API_SECRET"

  apply_secret bnctl-airflow-development-ns airflow-jwt-secret \
    --from-literal=jwt-secret="$JWT_SECRET"

  apply_secret bnctl-airflow-development-ns airflow-metadata \
    --from-literal=connection="postgresql+psycopg2://airflow:${DEV_PASS}@${PG_HOST}:5432/airflow"

  apply_secret bnctl-airflow-development-ns airflow-minio-conn \
    --from-literal=connection="aws://${MINIO_USER}:${DEV_PASS}@?endpoint_url=http://minio.bnctl-minio-development-ns:9000"

  apply_secret bnctl-spark2-development-ns minio-credentials \
    --from-literal=AWS_ACCESS_KEY_ID="$MINIO_USER" \
    --from-literal=AWS_SECRET_ACCESS_KEY="$DEV_PASS"

  apply_secret bnctl-hive-development-ns hive-metastore-secret \
    --from-literal=metastore-db-url="jdbc:postgresql://${PG_HOST}:5432/hive_metastore" \
    --from-literal=metastore-db-user="hive_user" \
    --from-literal=metastore-db-password="$DEV_PASS"

  # Kafka/Debezium — MSSQL trên Windows host (Admin@123456)
  apply_secret bnctl-kafka-development-ns mssql-credentials \
    --from-literal=MSSQL_PASSWORD="Admin@123456"

  apply_secret bnctl-jenkins-development-ns jenkins-casc-secrets \
    --from-literal=GITLAB_API_TOKEN="dev-placeholder" \
    --from-literal=KUBECONFIG_B64="$(${KUBECTL} config view --raw | base64 -w0)"

else
  info "Skipping secrets (--skip-secrets)."
fi

# ── [1] MinIO ─────────────────────────────────────────────────────────────────
step "[1/9] MinIO"
helm_deploy minio minio/minio 5.1.0 "$SCRIPT_DIR/minio/values-dev.yaml" bnctl-minio-development-ns
wait_deploy minio bnctl-minio-development-ns 300s

# ── [2] PostgreSQL ────────────────────────────────────────────────────────────
step "[2/9] PostgreSQL"
helm_deploy cluster bitnami/postgresql 18.0.11 "$SCRIPT_DIR/postgres/values-dev.yaml" bnctl-postgres-development-ns
wait_sts cluster-postgresql bnctl-postgres-development-ns 300s

if [[ "$SKIP_INIT_DB" == "false" ]]; then
  info "Initializing DWH databases..."
  $KUBECTL exec -i -n bnctl-postgres-development-ns cluster-postgresql-0 -c postgresql -- \
    sh -c 'PGPASSWORD=$(cat $POSTGRES_PASSWORD_FILE) psql -U postgres -v ON_ERROR_STOP=1' \
    < "$SCRIPT_DIR/postgres/init-dwh-databases.sql" \
    && info "  ✓ DWH databases ready" \
    || warn "  ✗ init-dwh-databases FAILED — tiếp tục (có thể đã tồn tại)"
else
  info "Skipping DB init (--skip-init-db)."
fi

# Fix role passwords nếu roles đã tồn tại với password cũ
info "Ensuring role passwords match secrets..."
$KUBECTL exec -n bnctl-postgres-development-ns cluster-postgresql-0 -- \
  bash -c "PGPASSWORD='$DEV_PASS' psql -U postgres -c \"
    ALTER ROLE airflow PASSWORD '${DEV_PASS}';
    ALTER ROLE hive_user PASSWORD '${DEV_PASS}';
  \"" 2>/dev/null || true

# ── [3] Redis ─────────────────────────────────────────────────────────────────
step "[3/9] Redis"
helm_deploy redis-ha bitnami/redis 23.1.3 "$SCRIPT_DIR/redis/values-dev.yaml" bnctl-redis-development-ns
wait_sts redis-ha-master bnctl-redis-development-ns 180s

# ── [4] Hive Metastore ────────────────────────────────────────────────────────
step "[4/9] Hive Metastore"
$KUBECTL apply -f "$SCRIPT_DIR/hive/manifests-dev/"
wait_deploy hive-metastore bnctl-hive-development-ns 180s

# ── [5] Dremio (OSS) ─────────────────────────────────────────────────────────
step "[5/9] Dremio OSS"
$KUBECTL apply -f "$SCRIPT_DIR/dremio/manifests-dev/"
wait_deploy dremio bnctl-dremio-development-ns 300s

# ── [6] Kafka (Strimzi) ───────────────────────────────────────────────────────
step "[6/9] Kafka (Strimzi)"
helm_deploy strimzi-operator strimzi/strimzi-kafka-operator 0.45.0 \
  "$SCRIPT_DIR/kafka/values-dev.yaml" bnctl-kafka-development-ns
info "Waiting for Strimzi operator..."
$KUBECTL wait deployment/strimzi-cluster-operator \
  -n bnctl-kafka-development-ns --for=condition=available --timeout=120s

info "Applying KafkaNodePool + Kafka CR..."
$KUBECTL apply -f "$SCRIPT_DIR/kafka/kafka-nodepool-dev.yaml"
$KUBECTL apply -f "$SCRIPT_DIR/kafka/kafka-cr.yaml"

info "Deploying kafka-ui..."
$KUBECTL apply -f "$SCRIPT_DIR/kafka/mssql-kafkaui-dev.yaml" -n bnctl-kafka-development-ns

info "Waiting for Kafka brokers ready (up to 5m)..."
$KUBECTL wait pod -l strimzi.io/name=cdc-kafka \
  -n bnctl-kafka-development-ns --for=condition=ready --timeout=300s || \
  warn "Kafka brokers not ready in 5m — apply Debezium connector sau"

info "Applying Debezium Connect + Connector CR..."
$KUBECTL apply -f "$SCRIPT_DIR/kafka/kafka-connect-cr-dev.yaml"

# ── [7] Spark Operator ────────────────────────────────────────────────────────
step "[7/9] Spark Operator"
helm_deploy spark-operator spark-operator/spark-operator 2.5.0 \
  "$SCRIPT_DIR/spark-operator/values-dev.yaml" spark-operator
wait_deploy spark-operator-controller spark-operator 120s

# ── [8] Airflow ───────────────────────────────────────────────────────────────
step "[8/9] Airflow"
helm_deploy airflow apache-airflow/airflow 1.18.0 \
  "$SCRIPT_DIR/airflow/values-dev.yaml" bnctl-airflow-development-ns
wait_deploy airflow-scheduler bnctl-airflow-development-ns 600s

# ── [9] Jenkins ───────────────────────────────────────────────────────────────
step "[9/9] Jenkins"
helm_deploy jenkins jenkins/jenkins 5.8.93 \
  "$SCRIPT_DIR/jenkins/values-dev.yaml" bnctl-jenkins-development-ns
wait_sts jenkins bnctl-jenkins-development-ns 300s

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}╔══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║  ✓ Dev stack deployed                                        ║${NC}"
echo -e "${GREEN}╚══════════════════════════════════════════════════════════════╝${NC}"
echo ""
echo "Endpoints:"
echo "  Airflow   http://localhost:31080"
echo "  MinIO     http://localhost:31001  (user: minioadmin / $DEV_PASS)"
echo "  Dremio    http://localhost:31047"
echo "  Jenkins   http://localhost:31006"
echo ""
echo "Verify pods:"
echo "  kubectl --context=docker-desktop get pods -A | grep -vE 'Running|Completed|kube-system'"
echo ""
echo "Nếu Debezium connector chưa RUNNING:"
echo "  kubectl --context=docker-desktop get kafkaconnector -n bnctl-kafka-development-ns"
