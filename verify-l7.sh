#!/usr/bin/env bash
# =====================================================================
#  Kiểm thử NetworkPolicy L7 (Cilium): lọc theo HTTP method + path
#  - Chạy 1 pod gắn nhãn app=frontend, gọi backend bằng nhiều method/path.
#  - Request hợp lệ phải ĐẾN được ứng dụng (mã 200/404/422 của FastAPI).
#  - Request không có trong policy phải bị Cilium trả 403 (Access denied).
#  - Thoát mã 1 nếu có FAIL; STRICT=1 coi SKIP là lỗi.
# =====================================================================
export MSYS_NO_PATHCONV=1
NAMESPACE="micro-app"
PASS=0; FAIL=0; SKIP=0

if ! command -v kubectl >/dev/null 2>&1; then echo "LỖI: không tìm thấy kubectl."; exit 2; fi
if ! kubectl get crd ciliumnetworkpolicies.cilium.io >/dev/null 2>&1; then
  echo "LỖI: cluster hiện tại không có Cilium (thiếu CRD CiliumNetworkPolicy)."
  echo "      Kiểm tra context bằng: kubectl config current-context"
  exit 2
fi
if ! kubectl get ciliumnetworkpolicy backend-l7 -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "LỖI: chưa apply k8s/l7/policies-l7.yaml (thiếu CiliumNetworkPolicy backend-l7)."
  exit 2
fi

read -r -d '' POD_SCRIPT <<'EOS'
sleep 2
t() {
  if [ -n "$4" ]; then
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 -X "$2" -H "Content-Type: application/json" -d "$4" "http://backend:8000$3")
  else
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 -X "$2" "http://backend:8000$3")
  fi
  echo "RESULT:$1:$code"
}
t health GET /health
t status GET /status
t items-list GET /items
t items-add POST /items '{}'
t items-update POST /items/update '{"id":0,"name":"x","price":1}'
t items-delete POST /items/delete '{"id":0}'
t delete-method DELETE /items/1
t put-method PUT /items '{}'
t swagger-docs GET /docs
t openapi-json GET /openapi.json
t admin-path GET /admin
EOS

echo "=================================================="
echo " KIỂM THỬ NETWORK POLICY L7 (CILIUM)"
echo "=================================================="
echo "Đang chạy pod kiểm thử (nhãn app=frontend)..."
OUT=$(kubectl run "l7-$RANDOM" -n "$NAMESPACE" --rm -i --restart=Never --image=curlimages/curl \
      --labels="app=frontend" --command -- sh -c "$POD_SCRIPT" 2>&1 </dev/null)

# check <tên> <kỳ vọng> <mô tả>
#   kỳ vọng ALLOW:<mã>  = request đến được ứng dụng và FastAPI trả đúng mã đó
#   kỳ vọng DENY        = bị Cilium chặn (HTTP 403)
check() {
  local name="$1" expect="$2" desc="$3" code
  code=$(echo "$OUT" | grep -o "RESULT:$name:[0-9]*" | head -1 | cut -d: -f3)
  echo -n "$desc: "
  if [ -z "$code" ]; then echo "SKIP (không có kết quả từ pod)"; SKIP=$((SKIP+1)); return; fi
  if [ "$expect" = "DENY" ]; then
    if [ "$code" = "403" ]; then echo "PASS (Bị chặn ở L7, HTTP 403)"; PASS=$((PASS+1))
    else echo "FAIL (Không bị chặn, nhận HTTP $code)"; FAIL=$((FAIL+1)); fi
  else
    local want="${expect#ALLOW:}"
    if [ "$code" = "$want" ]; then echo "PASS (Được phép, ứng dụng trả HTTP $code)"; PASS=$((PASS+1))
    else echo "FAIL (Kỳ vọng HTTP $want, nhận $code)"; FAIL=$((FAIL+1)); fi
  fi
}

echo
echo "--- Request HỢP LỆ (phải đến được ứng dụng) ---"
check health          ALLOW:200 "[L7-1] GET  /health"
check status          ALLOW:200 "[L7-2] GET  /status"
check items-list      ALLOW:200 "[L7-3] GET  /items"
check items-add       ALLOW:422 "[L7-4] POST /items (body sai -> 422 từ FastAPI)"
check items-update    ALLOW:404 "[L7-5] POST /items/update (id không tồn tại -> 404)"
check items-delete    ALLOW:404 "[L7-6] POST /items/delete (id không tồn tại -> 404)"
echo
echo "--- Request TRÁI POLICY (phải bị Cilium chặn) ---"
check delete-method   DENY      "[L7-7] DELETE /items/1 (method không được phép)"
check put-method      DENY      "[L7-8] PUT    /items   (method không được phép)"
check swagger-docs    DENY      "[L7-9] GET    /docs    (path không được phép)"
check openapi-json    DENY      "[L7-10] GET   /openapi.json (path không được phép)"
check admin-path      DENY      "[L7-11] GET   /admin   (path không tồn tại trong policy)"

echo
echo "=================================================="
echo " TỔNG KẾT L7: $PASS PASS · $FAIL FAIL · $SKIP SKIP"
if [ "$FAIL" -gt 0 ]; then echo " => CÓ PHÉP THỬ THẤT BẠI, kiểm tra lại CiliumNetworkPolicy."
elif [ "$SKIP" -gt 0 ]; then echo " => Không có FAIL nhưng có SKIP (không kết luận được)."
else echo " => TẤT CẢ PHÉP THỬ L7 ĐỀU ĐẠT."; fi
echo "=================================================="
[ "$FAIL" -eq 0 ] || exit 1
[ "${STRICT:-0}" = "1" ] && [ "$SKIP" -gt 0 ] && exit 1
exit 0
