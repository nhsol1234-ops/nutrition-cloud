#!/usr/bin/env bash
# 2일차: DB 스키마 + Nutrition Service API + Food Service 식품 등록/조회 API
# 사용법: cd ~/nutrition-cloud && bash setup_day2.sh && sudo docker compose up -d --build
set -e

# ===============================================================
# food_service : foods 테이블 + 식품 등록/조회
#   (바코드 API 조회와 OCR 저장은 12/4~12/5에 이 위에 붙인다)
# ===============================================================
cat > food_service/app/main.py <<'EOF'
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
EOF

# ===============================================================
# nutrition_service : 사용자, 목표 계산, 식단 기록, 남은 영양소
# ===============================================================
cat > nutrition_service/app/targets.py <<'EOF'
"""하루 영양 목표 계산 (Mifflin-St Jeor 공식 기반 추정치)."""

ACTIVITY_FACTOR = {"sedentary": 1.2, "light": 1.375, "moderate": 1.55, "active": 1.725}
GOAL_CAL_ADJUST = {"diet": -500, "maintain": 0, "bulk": 300}
PROTEIN_G_PER_KG = {"diet": 1.6, "maintain": 1.2, "bulk": 1.8}
MIN_CALORIES = {"male": 1500, "female": 1200}
SODIUM_LIMIT_MG = 2000  # WHO 권고 상한


def calc_targets(sex: str, age: int, height_cm: float, weight_kg: float,
                 activity_level: str, goal: str) -> dict:
    bmr = 10 * weight_kg + 6.25 * height_cm - 5 * age + (5 if sex == "male" else -161)
    tdee = bmr * ACTIVITY_FACTOR[activity_level]
    calories = max(tdee + GOAL_CAL_ADJUST[goal], MIN_CALORIES[sex])

    protein_g = PROTEIN_G_PER_KG[goal] * weight_kg
    fat_g = calories * 0.25 / 9
    carbs_g = max((calories - protein_g * 4 - fat_g * 9) / 4, 0)
    sugar_g = calories * 0.10 / 4  # 당류는 총열량의 10% 이내

    return {
        "calories": round(calories),
        "carbs_g": round(carbs_g),
        "protein_g": round(protein_g),
        "fat_g": round(fat_g),
        "sugar_g": round(sugar_g),
        "sodium_mg": SODIUM_LIMIT_MG,
    }
EOF

cat > nutrition_service/app/main.py <<'EOF'
import os
from contextlib import contextmanager, asynccontextmanager
from datetime import date as Date, datetime, timedelta, timezone
from typing import Literal, Optional

import psycopg2
from psycopg2.extras import RealDictCursor
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

from .targets import calc_targets

DATABASE_URL = os.environ["DATABASE_URL"]
KST = timezone(timedelta(hours=9))

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id              SERIAL PRIMARY KEY,
    name            TEXT NOT NULL,
    sex             TEXT NOT NULL CHECK (sex IN ('male', 'female')),
    age             INTEGER NOT NULL,
    height_cm       DOUBLE PRECISION NOT NULL,
    weight_kg       DOUBLE PRECISION NOT NULL,
    activity_level  TEXT NOT NULL,
    goal            TEXT NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS meal_logs (
    id          SERIAL PRIMARY KEY,
    user_id     INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    barcode     TEXT NOT NULL,
    servings    DOUBLE PRECISION NOT NULL DEFAULT 1,
    eaten_date  DATE NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_meal_logs_user_date ON meal_logs (user_id, eaten_date);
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


app = FastAPI(title="Nutrition Service", lifespan=lifespan)


def today_kst() -> Date:
    return datetime.now(KST).date()


class UserIn(BaseModel):
    name: str = Field(min_length=1, max_length=50)
    sex: Literal["male", "female"]
    age: int = Field(ge=10, le=100)
    height_cm: float = Field(ge=100, le=250)
    weight_kg: float = Field(ge=30, le=250)
    activity_level: Literal["sedentary", "light", "moderate", "active"] = "light"
    goal: Literal["diet", "maintain", "bulk"] = "maintain"


class MealIn(BaseModel):
    barcode: str = Field(min_length=6, max_length=20, pattern=r"^\d+$")
    servings: float = Field(default=1, gt=0, le=20, description="먹은 개수(제공량 배수)")
    date: Optional[Date] = Field(default=None, description="비우면 오늘(KST)")


def get_user_or_404(cur, user_id: int) -> dict:
    cur.execute("SELECT * FROM users WHERE id = %s", (user_id,))
    user = cur.fetchone()
    if not user:
        raise HTTPException(status_code=404, detail="사용자를 찾을 수 없습니다")
    return user


def targets_of(user: dict) -> dict:
    return calc_targets(user["sex"], user["age"], user["height_cm"], user["weight_kg"],
                        user["activity_level"], user["goal"])


@app.get("/health")
def health():
    return {"service": "nutrition_service", "status": "ok"}


@app.get("/health/db")
def health_db():
    try:
        with db() as cur:
            cur.execute("SELECT 1")
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"DB 연결 실패: {e}")
    return {"service": "nutrition_service", "db": "ok"}


# ---------------- 사용자 / 목표 ----------------
@app.post("/users", status_code=201)
def create_user(u: UserIn):
    with db() as cur:
        cur.execute(
            """INSERT INTO users (name, sex, age, height_cm, weight_kg, activity_level, goal)
               VALUES (%(name)s, %(sex)s, %(age)s, %(height_cm)s, %(weight_kg)s,
                       %(activity_level)s, %(goal)s) RETURNING *""",
            u.model_dump(),
        )
        user = cur.fetchone()
    return {"user": user, "targets": targets_of(user)}


@app.get("/users/{user_id}")
def get_user(user_id: int):
    with db() as cur:
        user = get_user_or_404(cur, user_id)
    return {"user": user, "targets": targets_of(user)}


@app.put("/users/{user_id}")
def update_user(user_id: int, u: UserIn):
    with db() as cur:
        get_user_or_404(cur, user_id)
        cur.execute(
            """UPDATE users SET name=%(name)s, sex=%(sex)s, age=%(age)s, height_cm=%(height_cm)s,
               weight_kg=%(weight_kg)s, activity_level=%(activity_level)s, goal=%(goal)s
               WHERE id=%(id)s RETURNING *""",
            {**u.model_dump(), "id": user_id},
        )
        user = cur.fetchone()
    return {"user": user, "targets": targets_of(user)}


# ---------------- 식단 기록 ----------------
@app.post("/users/{user_id}/meals", status_code=201)
def add_meal(user_id: int, m: MealIn):
    with db() as cur:
        get_user_or_404(cur, user_id)
        cur.execute("SELECT barcode FROM foods WHERE barcode = %s", (m.barcode,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="등록되지 않은 바코드입니다. 먼저 식품을 등록하세요")
        cur.execute(
            """INSERT INTO meal_logs (user_id, barcode, servings, eaten_date)
               VALUES (%s, %s, %s, %s) RETURNING *""",
            (user_id, m.barcode, m.servings, m.date or today_kst()),
        )
        return cur.fetchone()


@app.get("/users/{user_id}/meals")
def list_meals(user_id: int, date: Optional[Date] = None):
    day = date or today_kst()
    with db() as cur:
        get_user_or_404(cur, user_id)
        cur.execute(
            """SELECT m.id, m.barcode, f.name, m.servings,
                      f.calories * m.servings AS calories,
                      f.carbs_g * m.servings AS carbs_g,
                      f.protein_g * m.servings AS protein_g,
                      f.fat_g * m.servings AS fat_g
               FROM meal_logs m JOIN foods f ON f.barcode = m.barcode
               WHERE m.user_id = %s AND m.eaten_date = %s
               ORDER BY m.id""",
            (user_id, day),
        )
        return {"date": day, "meals": cur.fetchall()}


@app.delete("/meals/{meal_id}", status_code=204)
def delete_meal(meal_id: int):
    with db() as cur:
        cur.execute("DELETE FROM meal_logs WHERE id = %s RETURNING id", (meal_id,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="기록을 찾을 수 없습니다")


# ---------------- 핵심: 오늘 남은 영양소 ----------------
@app.get("/users/{user_id}/summary")
def summary(user_id: int, date: Optional[Date] = None):
    day = date or today_kst()
    with db() as cur:
        user = get_user_or_404(cur, user_id)
        cur.execute(
            """SELECT COALESCE(SUM(f.calories  * m.servings), 0) AS calories,
                      COALESCE(SUM(f.carbs_g   * m.servings), 0) AS carbs_g,
                      COALESCE(SUM(f.protein_g * m.servings), 0) AS protein_g,
                      COALESCE(SUM(f.fat_g     * m.servings), 0) AS fat_g,
                      COALESCE(SUM(f.sugar_g   * m.servings), 0) AS sugar_g,
                      COALESCE(SUM(f.sodium_mg * m.servings), 0) AS sodium_mg,
                      COUNT(m.id) AS meal_count
               FROM meal_logs m JOIN foods f ON f.barcode = m.barcode
               WHERE m.user_id = %s AND m.eaten_date = %s""",
            (user_id, day),
        )
        consumed = cur.fetchone()

    targets = targets_of(user)
    nutrients = {}
    for key, target in targets.items():
        eaten = round(consumed[key], 1)
        nutrients[key] = {
            "target": target,
            "consumed": eaten,
            "remaining": round(target - eaten, 1),  # 음수면 초과
            # 칼로리·탄단지는 '채울 목표', 당류·나트륨은 '넘지 말 상한'
            "kind": "limit" if key in ("sugar_g", "sodium_mg") else "goal",
        }
    return {"date": day, "user": user["name"], "goal": user["goal"],
            "meal_count": consumed["meal_count"], "nutrients": nutrients}
EOF

echo "완료. 다음 명령으로 다시 빌드하세요: sudo docker compose up -d --build"
echo "그다음 http://localhost:8002/docs 와 http://localhost:8001/docs 에서 API를 직접 눌러볼 수 있어요."
