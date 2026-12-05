#!/usr/bin/env bash
# Triển khai ứng dụng lên cluster kind đang chạy (dùng trong CI).
# Cách dùng: bash scripts/ci-deploy.sh <tên-cluster-kind>
set -euo pipefail

CLUSTER="${1:?Cần truyền tên cluster kind, ví dụ: microseg}"

# Lấy đúng tag image backend đang khai báo trong k8s/workloads.yaml
IMAGE=$(grep -oE 'microsegmentation-lab-backend:[A-Za-z0-9._-]+' k8s/workloads.yaml | head -1)
echo ">>> Image backend: $IMAGE"
docker build -t "$IMAGE" ./backend
kind load docker-image "$IMAGE" --name "$CLUSTER"

echo ">>> Tạo namespace và Secret (mật khẩu ngẫu nhiên, không lưu trong Git)"
kubectl create namespace micro-app --dry-run=client -o yaml | kubectl apply -f -
DB_PASS=$(openssl rand -hex 16)
kubectl create secret generic db-secret -n micro-app \
  --from-literal=POSTGRES_USER=dbuser \
  --from-literal=POSTGRES_PASSWORD="$DB_PASS" \
  --from-literal=POSTGRES_DB=appdb \
  --from-literal=DATABASE_URL="postgresql://dbuser:${DB_PASS}@database:5432/appdb" \
  --dry-run=client -o yaml | kubectl apply -f -

echo ">>> Triển khai workload"
kubectl apply -f k8s/workloads.yaml
kubectl apply -f k8s/frontend-config.yaml

for d in database backend frontend; do
  kubectl rollout status "deployment/$d" -n micro-app --timeout=300s
done
echo ">>> Ứng dụng đã sẵn sàng"
