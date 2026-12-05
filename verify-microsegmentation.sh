#!/usr/bin/env bash
# =====================================================================
#  Kiểm thử tự động NetworkPolicy (Zero-Trust Microsegmentation)
#  - Mỗi phép thử tạo 1 pod tạm thời gắn nhãn tương ứng, rồi thử kết nối.
#  - Mỗi pod chờ 2 giây trước khi chạy lệnh để kubectl kịp nối vào (tránh mất kết quả).
#  - Kết quả đọc từ chuỗi RESULT:... in ra trong pod (không dựa vào mã thoát),
#    nên lỗi DNS / lỗi kéo image sẽ báo SKIP chứ KHÔNG báo PASS giả.
#  - Thoát mã 1 nếu có phép thử FAIL; STRICT=1 coi SKIP cũng là lỗi (dùng trong CI).
# =====================================================================

export MSYS_NO_PATHCONV=1          # Git Bash trên Windows: không tự đổi /dev/null thành đường dẫn Windows

NAMESPACE="micro-app"              # namespace của ứng dụng
OUTSIDE_NS="default"               # namespace "bên ngoài" để thử truy cập từ ngoài vào
INTERNET_IP="1.1.1.1"              # đích Internet dùng cho phép thử egress (dùng IP để không phụ thuộc DNS)
INTERNET_PORT="443"

PASS=0; FAIL=0; SKIP=0
TARGET_IP=""                       # IP của pod đích thay thế (khi pod không ra được Internet)

cleanup() { kubectl delete pod egress-target -n "$OUTSIDE_NS" --ignore-not-found --wait=false >/dev/null 2>&1; }
trap cleanup EXIT

# ----------------------- hàm hỗ trợ -----------------------
NC_TPL='sleep 2; out=$(nc -z -w __W__ __H__ __P__ 2>&1); rc=$?; if echo "$out" | grep -qi "bad address"; then echo RESULT:DNSFAIL; elif [ $rc -eq 0 ]; then echo RESULT:OPEN; else echo RESULT:BLOCKED; fi'
CURL_CMD='sleep 2; code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 3 http://backend:8000/health); if [ "$code" = "200" ]; then echo RESULT:OPEN; else echo RESULT:BLOCKED; fi'

nc_cmd() { local c="${NC_TPL//__H__/$1}"; c="${c//__P__/$2}"; echo "${c//__W__/${3:-3}}"; }

# probe <namespace> <labels> <image> <lệnh sh>  ->  in ra OPEN | BLOCKED | DNSFAIL | ERROR
probe() {
  local ns="$1" labels="$2" image="$3" cmd="$4" out
  out=$(kubectl run "vt-$RANDOM" -n "$ns" --rm -i --restart=Never \
        --image="$image" --labels="$labels" --command -- sh -c "$cmd" 2>&1 </dev/null)
  case "$out" in
    *RESULT:OPEN*)    echo OPEN ;;
    *RESULT:BLOCKED*) echo BLOCKED ;;
    *RESULT:DNSFAIL*) echo DNSFAIL ;;
    *)                echo ERROR ;;
  esac
}

# report <tên phép thử> <kỳ vọng: OPEN|BLOCKED> <kết quả thực tế>
report() {
  local name="$1" expect="$2" actual="$3"
  echo -n "$name: "
  if [ "$actual" = "$expect" ]; then
    if [ "$expect" = "OPEN" ]; then echo "PASS (Được phép)"; else echo "PASS (Đã bị chặn)"; fi
    PASS=$((PASS+1))
  elif [ "$actual" = "DNSFAIL" ] || [ "$actual" = "ERROR" ]; then
    echo "SKIP (không kết luận được: $actual)"; SKIP=$((SKIP+1))
  else
    if [ "$expect" = "OPEN" ]; then echo "FAIL (Bị chặn ngoài ý muốn)"; else echo "FAIL (Không bị chặn)"; fi
    FAIL=$((FAIL+1))
  fi
}

# Tạo 1 pod web nhỏ ở namespace ngoài để làm đích thay thế cho Internet
setup_egress_target() {
  kubectl delete pod egress-target -n "$OUTSIDE_NS" --ignore-not-found --wait=true >/dev/null 2>&1
  kubectl run egress-target -n "$OUTSIDE_NS" --image=busybox --restart=Never \
    --labels="app=egress-target" --command -- httpd -f -p 8080 >/dev/null 2>&1 || return 1
  kubectl wait --for=condition=Ready pod/egress-target -n "$OUTSIDE_NS" --timeout=90s >/dev/null 2>&1 || return 1
  TARGET_IP=$(kubectl get pod egress-target -n "$OUTSIDE_NS" -o jsonpath='{.status.podIP}' 2>/dev/null)
  [ -n "$TARGET_IP" ]
}

skip() { echo "$1: SKIP ($2)"; SKIP=$((SKIP+1)); }

# ----------------------- kiểm tra môi trường -----------------------
echo "=================================================="
echo " BẮT ĐẦU KIỂM THỬ NÂNG CAO K8S NETWORK POLICY"
echo "=================================================="

if ! command -v kubectl >/dev/null 2>&1; then
  echo "LỖI: không tìm thấy kubectl. Hãy chạy script bằng Git Bash (hoặc terminal có kubectl)."
  exit 2
fi
if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
  echo "LỖI: không thấy namespace '$NAMESPACE'. Hãy apply k8s/workloads.yaml trước."
  exit 2
fi

echo
echo "--- Nhóm A: luồng trong ứng dụng ---"

# Test 1: Frontend -> Backend (phải thành công)
r=$(probe "$NAMESPACE" "app=frontend" "curlimages/curl" "$CURL_CMD")
report "[Test 1] Frontend -> Backend (TCP 8000)" OPEN "$r"

# Test 2: Frontend -> Database (phải bị chặn theo Zero-Trust)
r=$(probe "$NAMESPACE" "app=frontend" "busybox" "$(nc_cmd database 5432)")
report "[Test 2] Frontend -> Database (TCP 5432)" BLOCKED "$r"

# Test 3: Backend -> Database (phải thành công)
r=$(probe "$NAMESPACE" "app=backend" "busybox" "$(nc_cmd database 5432)")
report "[Test 3] Backend -> Database (TCP 5432)" OPEN "$r"

# Test 4: Pod lạ -> Backend (giả lập kẻ tấn công, phải bị chặn)
r=$(probe "$NAMESPACE" "app=rogue" "busybox" "$(nc_cmd backend 8000)")
report "[Test 4] Pod lạ -> Backend (TCP 8000)" BLOCKED "$r"

echo
echo "--- Nhóm B: chặn đi ra ngoài (egress) ---"

# Chọn đích "bên ngoài": ưu tiên Internet; nếu pod không ra được Internet thì dùng
# 1 pod ở namespace khác làm đích thay thế. Luôn có đối chứng: pod ở namespace
# không có policy phải kết nối được tới đích đó thì kết quả "bị chặn" mới có giá trị.
DEST_HOST=""; DEST_PORT=""; DEST_NAME=""
ctl=$(probe "$OUTSIDE_NS" "app=control" "busybox" "$(nc_cmd "$INTERNET_IP" "$INTERNET_PORT" 6)")
if [ "$ctl" = "OPEN" ]; then
  DEST_HOST="$INTERNET_IP"; DEST_PORT="$INTERNET_PORT"; DEST_NAME="Internet"
else
  echo "(Pod không ra được Internet [đối chứng: $ctl] -> dùng pod đích thay thế ở namespace '$OUTSIDE_NS')"
  if setup_egress_target; then
    ctl2=$(probe "$OUTSIDE_NS" "app=control" "busybox" "$(nc_cmd "$TARGET_IP" 8080 6)")
    if [ "$ctl2" = "OPEN" ]; then
      DEST_HOST="$TARGET_IP"; DEST_PORT="8080"; DEST_NAME="Pod ngoài namespace"
    fi
  fi
fi

if [ -n "$DEST_HOST" ]; then
  # Test 5: Database -> đích bên ngoài (phải bị chặn: database-policy có egress: [])
  r=$(probe "$NAMESPACE" "app=database" "busybox" "$(nc_cmd "$DEST_HOST" "$DEST_PORT" 6)")
  report "[Test 5] Database -> $DEST_NAME (TCP $DEST_PORT)" BLOCKED "$r"

  # Test 6: Backend -> đích bên ngoài (phải bị chặn: default-deny egress)
  r=$(probe "$NAMESPACE" "app=backend" "busybox" "$(nc_cmd "$DEST_HOST" "$DEST_PORT" 6)")
  report "[Test 6] Backend -> $DEST_NAME (TCP $DEST_PORT)" BLOCKED "$r"
else
  skip "[Test 5] Database -> bên ngoài" "không có đích nào để đối chứng"
  skip "[Test 6] Backend -> bên ngoài" "không có đích nào để đối chứng"
fi

echo
echo "--- Nhóm C: truy cập từ bên ngoài namespace ---"

# Test 7a: Pod ở namespace khác (giả mạo nhãn app=frontend) -> Backend
r=$(probe "$OUTSIDE_NS" "app=frontend" "busybox" "$(nc_cmd backend.$NAMESPACE.svc.cluster.local 8000)")
report "[Test 7a] Bên ngoài (giả nhãn frontend) -> Backend (TCP 8000)" BLOCKED "$r"

# Test 7b: Pod ở namespace khác (giả mạo nhãn app=backend) -> Database
r=$(probe "$OUTSIDE_NS" "app=backend" "busybox" "$(nc_cmd database.$NAMESPACE.svc.cluster.local 5432)")
report "[Test 7b] Bên ngoài (giả nhãn backend) -> Database (TCP 5432)" BLOCKED "$r"

# ----------------------- tổng kết -----------------------
echo
echo "=================================================="
echo " TỔNG KẾT: $PASS PASS · $FAIL FAIL · $SKIP SKIP"
if [ "$FAIL" -gt 0 ]; then
  echo " => CÓ PHÉP THỬ THẤT BẠI, hãy kiểm tra lại NetworkPolicy."
elif [ "$SKIP" -gt 0 ]; then
  echo " => Không có FAIL, nhưng có phép thử SKIP (không kết luận được)."
else
  echo " => TẤT CẢ PHÉP THỬ ĐỀU ĐẠT."
fi
echo "=================================================="

[ "$FAIL" -eq 0 ] || exit 1
# STRICT=1 (dùng trong CI): coi phép thử SKIP là lỗi để tránh "xanh giả"
[ "${STRICT:-0}" = "1" ] && [ "$SKIP" -gt 0 ] && exit 1
exit 0
