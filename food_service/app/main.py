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
