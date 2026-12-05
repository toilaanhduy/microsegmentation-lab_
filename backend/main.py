import os
import socket
import time
from fastapi import FastAPI, HTTPException, status
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field
import psycopg2
from psycopg2.extras import RealDictCursor

APP_VERSION = "3.1.0"
START_TIME = time.time()

app = FastAPI(
    title="Microsegmentation Lab API",
    version=APP_VERSION,
    description="Backend API phục vụ hệ thống phân đoạn vi mô Zero-Trust"
)

# CORS: frontend gọi API cùng origin qua Nginx nên mặc định KHÔNG cần CORS.
# Chỉ bật khi khai báo biến môi trường CORS_ORIGINS, ví dụ: "https://a.com,https://b.com"
_origins = [o.strip() for o in os.getenv("CORS_ORIGINS", "").split(",") if o.strip()]
if _origins:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=_origins,
        allow_credentials=False,
        allow_methods=["GET", "POST"],
        allow_headers=["Content-Type"],
    )

# Thông tin kết nối lấy từ biến môi trường (Kubernetes Secret / file .env của Docker Compose).
# Không đặt mật khẩu mặc định trong mã nguồn.
DATABASE_URL = os.getenv("DATABASE_URL")
if not DATABASE_URL:
    raise RuntimeError("Thiếu biến môi trường DATABASE_URL")

def fail(user_message: str, error: Exception):
    """Ghi chi tiết lỗi vào log phía máy chủ, chỉ trả thông báo chung cho client."""
    print(f" [ERROR] {user_message}: {error}")
    raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail=user_message)

def get_db_connection():
    """Tạo kết nối tới PostgreSQL với RealDictCursor để trả về JSON dạng key-value"""
    return psycopg2.connect(DATABASE_URL, cursor_factory=RealDictCursor)

# Tự động khởi tạo bảng cơ sở dữ liệu khi khởi động ứng dụng
@app.on_event("startup")
def startup_database():
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute("""
            CREATE TABLE IF NOT EXISTS products (
                id SERIAL PRIMARY KEY,
                name VARCHAR(255) NOT NULL,
                price NUMERIC(12, 2) NOT NULL CHECK (price >= 0),
                created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
            );
        """)
        conn.commit()
        cur.close()
        conn.close()
        print(" [INFO] Khởi tạo bảng 'products' trong PostgreSQL thành công!")
    except Exception as e:
        print(f" [ERROR] Lỗi kết nối hoặc khởi tạo DB: {e}")

class ProductCreate(BaseModel):
    name: str = Field(..., min_length=1, max_length=255, description="Tên sản phẩm")
    price: float = Field(..., gt=0, le=9_999_999_999, description="Giá sản phẩm phải lớn hơn 0")

class ProductUpdate(BaseModel):
    id: int
    name: str = Field(..., min_length=1, max_length=255, description="Tên sản phẩm")
    price: float = Field(..., gt=0, le=9_999_999_999, description="Giá sản phẩm phải lớn hơn 0")

class DeleteRequest(BaseModel):
    id: int

@app.get("/health", tags=["System"])
def health_check():
    return {"status": "healthy", "service": "backend-api"}

@app.get("/status", tags=["System"])
def system_status():
    """Trạng thái chi tiết: phục vụ trang Bảo mật trên giao diện."""
    db_ok = False
    latency_ms = None
    products = None
    started = time.perf_counter()
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute("SELECT COUNT(*) AS n FROM products;")
        products = cur.fetchone()["n"]
        cur.close()
        conn.close()
        db_ok = True
        latency_ms = round((time.perf_counter() - started) * 1000, 1)
    except Exception as e:
        print(f" [ERROR] /status không kết nối được DB: {e}")
    return {
        "status": "ok" if db_ok else "degraded",
        "service": "backend-api",
        "version": APP_VERSION,
        "hostname": socket.gethostname(),  # tên Pod khi chạy trên Kubernetes
        "uptime_seconds": int(time.time() - START_TIME),
        "database": {"ok": db_ok, "latency_ms": latency_ms, "products": products},
    }

@app.get("/items", tags=["Products"])
def get_products():
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute("SELECT id, name, price, created_at FROM products ORDER BY id DESC;")
        items = cur.fetchall()
        cur.close()
        conn.close()
        return items
    except Exception as e:
        fail("Lỗi truy vấn cơ sở dữ liệu", e)

@app.post("/items", status_code=status.HTTP_201_CREATED, tags=["Products"])
def create_product(product: ProductCreate):
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute(
            "INSERT INTO products (name, price) VALUES (%s, %s) RETURNING id, name, price, created_at;",
            (product.name, product.price)
        )
        new_item = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return new_item
    except Exception as e:
        fail("Không thể thêm sản phẩm", e)

# Endpoint nhận POST kèm JSON Body để sửa sản phẩm (cùng kiểu với /items/delete, đi qua Nginx proxy)
@app.post("/items/update", tags=["Products"])
def update_product(data: ProductUpdate):
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute(
            "UPDATE products SET name = %s, price = %s WHERE id = %s "
            "RETURNING id, name, price, created_at;",
            (data.name, data.price, data.id)
        )
        updated = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        if not updated:
            raise HTTPException(status_code=404, detail="Không tìm thấy sản phẩm cần sửa")
        return updated
    except HTTPException as he:
        raise he
    except Exception as e:
        fail("Lỗi khi sửa sản phẩm", e)

# Endpoint nhận POST kèm JSON Body để xóa sản phẩm an toàn qua Nginx proxy
@app.post("/items/delete", tags=["Products"])
def delete_product_by_json(data: DeleteRequest):
    try:
        conn = get_db_connection()
        cur = conn.cursor()
        cur.execute("DELETE FROM products WHERE id = %s RETURNING id;", (data.id,))
        deleted = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        if not deleted:
            raise HTTPException(status_code=404, detail="Không tìm thấy sản phẩm cần xóa")
        return {"message": "Đã xóa sản phẩm thành công", "id": data.id}
    except HTTPException as he:
        raise he
    except Exception as e:
        fail("Lỗi khi xóa sản phẩm", e)
