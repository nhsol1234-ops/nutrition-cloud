import hashlib
import hmac
import os
import secrets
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
-- 로그인용 컬럼 (이미 있는 DB에도 안전하게 추가)
ALTER TABLE users ADD COLUMN IF NOT EXISTS pin_hash     TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS fail_count   INTEGER NOT NULL DEFAULT 0;
ALTER TABLE users ADD COLUMN IF NOT EXISTS locked_until TIMESTAMPTZ;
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
    # 이름 중복 방지(대소문자 무시). 이미 중복된 이름이 있으면 건너뛰고 서비스는 계속 뜬다.
    try:
        with db() as cur:
            cur.execute("CREATE UNIQUE INDEX IF NOT EXISTS uq_users_name ON users (lower(name))")
    except Exception as e:
        print(f"[warn] 이름 유일 인덱스를 만들지 못했습니다(중복 이름 존재?): {e}", flush=True)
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


class SignupIn(UserIn):
    pin: str = Field(pattern=r"^\d{4,6}$", description="숫자 4~6자리")


class LoginIn(BaseModel):
    name: str = Field(min_length=1, max_length=50)
    pin: str = Field(pattern=r"^\d{4,6}$")


MAX_FAILS = 5
LOCK_SECONDS = 60


def hash_pin(pin: str) -> str:
    salt = secrets.token_hex(16)
    h = hashlib.pbkdf2_hmac("sha256", pin.encode(), bytes.fromhex(salt), 200_000)
    return f"{salt}${h.hex()}"


def check_pin(pin: str, stored: str) -> bool:
    salt, h = stored.split("$", 1)
    cand = hashlib.pbkdf2_hmac("sha256", pin.encode(), bytes.fromhex(salt), 200_000).hex()
    return hmac.compare_digest(cand, h)


def public(user: dict) -> dict:
    """화면으로 내보낼 때 PIN 관련 값은 절대 포함하지 않는다."""
    return {k: v for k, v in user.items() if k not in ("pin_hash", "fail_count", "locked_until")}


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
    return {"user": public(user), "targets": targets_of(user)}


@app.get("/users/{user_id}")
def get_user(user_id: int):
    with db() as cur:
        user = get_user_or_404(cur, user_id)
    return {"user": public(user), "targets": targets_of(user)}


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
    return {"user": public(user), "targets": targets_of(user)}


# ---------------- 가입 / 로그인 (이름 + PIN) ----------------
@app.post("/auth/signup", status_code=201)
def signup(u: SignupIn):
    data = u.model_dump()
    pin = data.pop("pin")
    with db() as cur:
        cur.execute("SELECT 1 FROM users WHERE lower(name) = lower(%s)", (data["name"],))
        if cur.fetchone():
            raise HTTPException(status_code=409, detail="이미 있는 이름이에요. 로그인하거나 다른 이름을 써 주세요")
        cur.execute(
            """INSERT INTO users (name, sex, age, height_cm, weight_kg, activity_level, goal, pin_hash)
               VALUES (%(name)s, %(sex)s, %(age)s, %(height_cm)s, %(weight_kg)s,
                       %(activity_level)s, %(goal)s, %(pin_hash)s) RETURNING *""",
            {**data, "pin_hash": hash_pin(pin)},
        )
        user = cur.fetchone()
    return {"user": public(user), "targets": targets_of(user)}


@app.post("/auth/login")
def login(body: LoginIn):
    outcome, user = "ok", None
    with db() as cur:
        cur.execute("SELECT * FROM users WHERE lower(name) = lower(%s)", (body.name,))
        user = cur.fetchone()
        if not user:
            outcome = "bad"
        elif user["locked_until"] and user["locked_until"] > datetime.now(timezone.utc):
            outcome = "locked"
        elif user["pin_hash"] is None:
            # PIN이 없던 예전 계정: 처음 로그인할 때 입력한 PIN이 그 계정의 PIN이 된다
            cur.execute("UPDATE users SET pin_hash=%s, fail_count=0, locked_until=NULL WHERE id=%s",
                        (hash_pin(body.pin), user["id"]))
        elif check_pin(body.pin, user["pin_hash"]):
            cur.execute("UPDATE users SET fail_count=0, locked_until=NULL WHERE id=%s", (user["id"],))
        else:
            fails = user["fail_count"] + 1
            if fails >= MAX_FAILS:
                cur.execute("UPDATE users SET fail_count=0, locked_until=now() + %s * interval '1 second' WHERE id=%s",
                            (LOCK_SECONDS, user["id"]))
            else:
                cur.execute("UPDATE users SET fail_count=%s WHERE id=%s", (fails, user["id"]))
            outcome = "bad"
    # (예외는 DB 커밋이 끝난 뒤에 던진다: 실패 횟수가 롤백되면 잠금이 동작하지 않는다)
    if outcome == "locked":
        raise HTTPException(status_code=429, detail="로그인을 여러 번 틀렸어요. 1분 뒤에 다시 시도해 주세요")
    if outcome == "bad":
        raise HTTPException(status_code=401, detail="이름 또는 PIN이 맞지 않아요")
    return {"user": public(user), "targets": targets_of(user)}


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

