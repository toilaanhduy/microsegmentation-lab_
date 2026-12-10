# Microsegmentation Lab

Phân đoạn vi mô: từ ACL trên router đến Docker network và Kubernetes NetworkPolicy.
Ứng dụng quản lý sản phẩm 3 tầng, cô lập từng tầng theo nguyên tắc Default-Deny.

## Kiến trúc

```
Trình duyệt -> Frontend (Nginx :80) -> Backend (FastAPI :8000) -> Database (PostgreSQL :5432)
```

| Mạng Docker | internal | Thành viên |
|---|---|---|
| frontend_net | không | frontend |
| backend_net | có | frontend, backend |
| data_net | có | backend, database |

## Ma trận chính sách (Kubernetes, namespace `micro-app`)

| Nguồn | Đích | Cổng | Quyết định |
|---|---|---|---|
| Mọi nguồn | frontend | TCP 80 | Cho phép |
| frontend | backend | TCP 8000 | Cho phép |
| backend | database | TCP 5432 | Cho phép |
| Mọi Pod trong namespace | DNS | UDP/TCP 53 | Cho phép |
| Các luồng còn lại | | | Chặn |

## Cấu trúc thư mục

```
backend/          API FastAPI và Dockerfile
frontend/         Giao diện và cấu hình Nginx cho Docker Compose
k8s/              Workload, giao diện K8s, NetworkPolicy (l7/ cho Cilium)
kind/             Cấu hình cụm Calico và Cilium
scripts/          Script triển khai
verify-*.sh       Kiểm thử chính sách L3/L4 và L7
.github/workflows Pipeline CI
```

## Yêu cầu

Docker (kèm Compose), kind, kubectl, Helm (cho L7), openssl. Trên Windows dùng Git Bash.

## Chạy bằng Docker Compose

```bash
cp .env.example .env     # đổi POSTGRES_PASSWORD (chữ và số)
docker compose up -d --build
```

Mở http://localhost. Kiểm tra cô lập:

```bash
# Phải thất bại
docker exec tier1-frontend nc -z -w 3 database 5432
# Phải in OK
docker exec tier2-backend python -c "import socket; socket.create_connection(('database',5432),3); print('OK')"
```

Tắt: `docker compose down`

## Chạy trên Kubernetes với Calico (L3/L4)

```bash
kind create cluster --name microseg --config kind/calico.yaml
kubectl apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.2/manifests/calico.yaml
kubectl -n kube-system rollout status daemonset/calico-node --timeout=300s
kubectl wait --for=condition=Ready nodes --all --timeout=300s

bash scripts/ci-deploy.sh microseg
kubectl apply -f k8s/policies.yaml
sleep 10
STRICT=1 bash verify-microsegmentation.sh

kubectl port-forward -n micro-app svc/frontend 8080:80   # http://localhost:8080
```

## Chạy với Cilium (L7)

```bash
kind create cluster --name microseg-l7 --config kind/cilium.yaml
helm repo add cilium https://helm.cilium.io/
helm repo update
helm install cilium cilium/cilium --version 1.16.3 --namespace kube-system \
  --set image.pullPolicy=IfNotPresent --set ipam.mode=kubernetes \
  --set operator.replicas=1 --wait --timeout 10m
kubectl wait --for=condition=Ready nodes --all --timeout=300s

bash scripts/ci-deploy.sh microseg-l7
kubectl apply -f k8s/l7/policies-l7.yaml
sleep 15
STRICT=1 bash verify-microsegmentation.sh
STRICT=1 bash verify-l7.sh
```

Giao diện: http://localhost:30081

Lưu ý:

- Dùng `policies-l7.yaml` **thay cho** `policies.yaml`, không áp dụng cả hai.
- Chỉ chạy `ci-deploy.sh` một lần trên mỗi cụm mới vì script sinh mật khẩu database mới mỗi lần.

## API

| Method | Path | Chức năng |
|---|---|---|
| GET | /health | Kiểm tra dịch vụ |
| GET | /status | Trạng thái hệ thống và database |
| GET | /items | Danh sách sản phẩm |
| POST | /items | Thêm |
| POST | /items/update | Sửa |
| POST | /items/delete | Xóa |

Trên Docker Compose, giao diện gọi API qua tiền tố `/api/`.

## So sánh ACL, iptables và NetworkPolicy

| Tiêu chí | ACL Cisco | iptables | NetworkPolicy |
|---|---|---|---|
| Lọc theo | IP, giao thức, cổng | IP, cổng, interface, trạng thái | Nhãn Pod, namespace, ipBlock, cổng |
| Trạng thái | Stateless | Stateful (conntrack) | Stateful về hành vi |
| Thứ tự luật | Có | Có | Không |
| Hành động | permit, deny | ACCEPT, DROP, REJECT... | Chỉ cho phép |

## CI

GitHub Actions: build và quét Trivy, kiểm thử L3/L4 (Calico), kiểm thử L7 (Cilium).

## Hạn chế

- API chưa có xác thực, lưu lượng nội bộ chưa mã hóa TLS.
- Chưa có kiểm thử tự động cho Docker Compose.
- HPA cần metrics-server (chưa được cài trong các bước trên).
