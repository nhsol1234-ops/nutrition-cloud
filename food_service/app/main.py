import os
from contextlib import contextmanager, asynccontextmanager
from typing import Optional

import psycopg2
from psycopg2.extras import RealDictCursor
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

DATABASE_URL = os.environ["DATABASE_URL"]

SCHEMA = """
CREATE TABLE IF NOT EXISTS foods (
    barcode        TEXT PRIMARY KEY,
    name           TEXT NOT NULL,
    brand          TEXT,
    serving_desc   TEXT,
    calories       DOUBLE PRECISION NOT NULL,
    carbs_g        DOUBLE PRECISION NOT NULL DEFAULT 0,
    protein_g      DOUBLE PRECISION NOT NULL DEFAULT 0,
    fat_g          DOUBLE PRECISION NOT NULL DEFAULT 0,
    sugar_g        DOUBLE PRECISION NOT NULL DEFAULT 0,
    sodium_mg      DOUBLE PRECISION NOT NULL DEFAULT 0,
    source         TEXT NOT NULL DEFAULT 'manual',
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
"""


@contextmanager
def db():
    conn = psycopg2.connect(DATABASE_URL, cursor_factory=RealDictCursor)
    try:
        with conn:
            with conn.cursor() as cur:
                yield cur
    finally:
        conn.close()


@asynccontextmanager
async def lifespan(app: FastAPI):
    with db() as cur:
        cur.execute(SCHEMA)
    yield


app = FastAPI(title="Food Service", lifespan=lifespan)


class FoodIn(BaseModel):
    """영양성분은 제품 1회 제공량(또는 1개) 기준, 영양성분표에 적힌 값 그대로."""
    barcode: str = Field(min_length=6, max_length=20, pattern=r"^\d+$")
    name: str = Field(min_length=1, max_length=200)
    brand: Optional[str] = None
    serving_desc: Optional[str] = Field(default=None, description="예: '1봉지(90g)'")
    calories: float = Field(ge=0)
    carbs_g: float = Field(default=0, ge=0)
    protein_g: float = Field(default=0, ge=0)
    fat_g: float = Field(default=0, ge=0)
    sugar_g: float = Field(default=0, ge=0)
    sodium_mg: float = Field(default=0, ge=0)
    source: str = Field(default="manual", description="manual | api | ocr")


@app.get("/health")
def health():
    return {"service": "food_service", "status": "ok"}


@app.get("/health/db")
def health_db():
    try:
        with db() as cur:
            cur.execute("SELECT 1")
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"DB 연결 실패: {e}")
    return {"service": "food_service", "db": "ok"}


@app.post("/foods", status_code=201)
def upsert_food(food: FoodIn):
    """식품 저장. 같은 바코드가 있으면 덮어쓴다 (OCR 결과를 사용자가 수정해 다시 저장하는 경우)."""
    with db() as cur:
        cur.execute(
            """
            INSERT INTO foods (barcode, name, brand, serving_desc, calories, carbs_g,
                               protein_g, fat_g, sugar_g, sodium_mg, source)
            VALUES (%(barcode)s, %(name)s, %(brand)s, %(serving_desc)s, %(calories)s,
                    %(carbs_g)s, %(protein_g)s, %(fat_g)s, %(sugar_g)s, %(sodium_mg)s, %(source)s)
            ON CONFLICT (barcode) DO UPDATE SET
                name = EXCLUDED.name, brand = EXCLUDED.brand,
                serving_desc = EXCLUDED.serving_desc, calories = EXCLUDED.calories,
                carbs_g = EXCLUDED.carbs_g, protein_g = EXCLUDED.protein_g,
                fat_g = EXCLUDED.fat_g, sugar_g = EXCLUDED.sugar_g,
                sodium_mg = EXCLUDED.sodium_mg, source = EXCLUDED.source
            RETURNING *
            """,
            food.model_dump(),
        )
        return cur.fetchone()


@app.get("/foods/{barcode}")
def get_food(barcode: str):
    with db() as cur:
        cur.execute("SELECT * FROM foods WHERE barcode = %s", (barcode,))
        row = cur.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="등록되지 않은 바코드입니다")
    return row


@app.get("/foods")
def list_foods(limit: int = 50):
    with db() as cur:
        cur.execute("SELECT * FROM foods ORDER BY created_at DESC LIMIT %s", (min(limit, 200),))
        return cur.fetchall()


# ---------------- 바코드 조회: DB 캐시 -> 외부 API -> (없으면) OCR 안내 ----------------
from fastapi.responses import JSONResponse  # noqa: E402

from . import off  # noqa: E402


@app.get("/lookup/{barcode}")
def lookup(barcode: str):
    if not barcode.isdigit() or not (6 <= len(barcode) <= 20):
        raise HTTPException(status_code=422, detail="바코드는 숫자 6~20자리여야 합니다")

    # 1) 이미 저장된 식품이면 바로 반환
    with db() as cur:
        cur.execute("SELECT * FROM foods WHERE barcode = %s", (barcode,))
        row = cur.fetchone()
    if row:
        return {"found": True, "from": "db", "food": row}

    # 2) 외부 API(Open Food Facts) 조회
    try:
        result = off.fetch_from_off(barcode)
    except off.OffError as e:
        return JSONResponse(status_code=502, content={
            "found": False, "need_ocr": False,
            "message": f"외부 API 조회에 실패했습니다. 잠시 후 다시 시도하세요. ({e})"})

    # 3) 없으면 영양성분표 촬영(OCR)으로 등록하도록 안내
    if result is None:
        return JSONResponse(status_code=404, content={
            "found": False, "need_ocr": True,
            "message": "외부 API에 정보가 없습니다. 영양성분표를 촬영해 등록해 주세요."})

    food, basis = result
    # 4) 다음 조회부터는 DB에서 바로 쓰도록 저장
    saved = upsert_food(FoodIn(**food))
    return {"found": True, "from": "api", "basis": basis, "food": saved}


# ---------------- OCR: 영양성분표 사진 -> 초안 (저장은 사용자 확인 후 POST /foods) ----------------
from fastapi import File, Form, UploadFile  # noqa: E402

from . import ocr  # noqa: E402

MAX_IMAGE_BYTES = 10 * 1024 * 1024


@app.post("/ocr")
def ocr_label(
    barcode: str = Form(..., description="등록할 제품의 바코드 번호(숫자)"),
    image: UploadFile = File(..., description="영양성분표 사진 (jpg/png)"),
):
    """사진에서 영양소를 읽어 '초안'만 돌려준다. 값을 확인·수정한 뒤 POST /foods 로 저장한다."""
    if not barcode.isdigit() or not (6 <= len(barcode) <= 20):
        raise HTTPException(status_code=422, detail="바코드는 숫자 6~20자리여야 합니다")
    if not (image.content_type or "").startswith("image/"):
        raise HTTPException(status_code=415, detail="이미지 파일만 올릴 수 있습니다")
    data = image.file.read(MAX_IMAGE_BYTES + 1)
    if len(data) > MAX_IMAGE_BYTES:
        raise HTTPException(status_code=413, detail="이미지는 10MB 이하여야 합니다")

    try:
        lines = ocr.azure_read_lines(data)
    except ocr.OcrNotConfigured as e:
        raise HTTPException(status_code=503, detail=str(e))
    except ocr.OcrError as e:
        raise HTTPException(status_code=502, detail=str(e))

    parsed = ocr.parse_label(lines)
    draft = {"barcode": barcode, "name": "", "serving_desc": parsed["serving_desc"],
             **parsed["values"], "source": "ocr"}
    return {
        "draft": draft,                 # name 과 비어 있는(null) 값을 채워서 POST /foods 로 보내면 저장된다
        "missing": parsed["missing"],   # 못 읽은 항목
        "raw_lines": lines,             # 읽은 글자 전체 (디버깅/확인용)
    }
