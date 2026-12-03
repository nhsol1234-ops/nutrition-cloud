#!/usr/bin/env bash
# day8: 이름 + PIN 로그인 (다른 기기에서도 같은 사용자로 접속)
# 사용법: ~/nutrition-cloud 폴더에서  bash setup_day8.sh
# 선행 조건: setup_day7.sh 를 이미 적용했을 것 (gateway/static/vendor 가 있어야 함)
set -euo pipefail
[ -d nutrition_service/app ] && [ -d gateway/static/vendor ] || { echo "~/nutrition-cloud 폴더에서 실행하고, day7 을 먼저 적용했는지 확인하세요."; exit 1; }

cp nutrition_service/app/main.py nutrition_service/app/main.py.bak_day7
cp gateway/static/index.html gateway/static/index.html.bak_day7

cat > nutrition_service/app/main.py <<'EOF'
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

EOF

cat > gateway/static/index.html <<'EOF'
<!doctype html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>맞춤 영양성분 체크기</title>
<style>
  :root {
    --bg:#f4f6f3; --card:#ffffff; --ink:#1d2a24; --muted:#66756d; --line:#dfe5e0;
    --accent:#2f7d5b; --accent-ink:#ffffff; --track:#e6ebe7;
    --warn:#c98a12; --over:#c2402f; --soft:#eef5f1;
  }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#141a17; --card:#1d2622; --ink:#e7eee9; --muted:#97a69d; --line:#2d3a34;
            --accent:#4cae85; --accent-ink:#0f1a14; --track:#2a352f; --soft:#22302a; }
  }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink);
         font:15px/1.5 -apple-system,"Noto Sans KR","Malgun Gothic",system-ui,sans-serif; }
  .wrap { max-width:720px; margin:0 auto; padding:20px 16px 60px; }
  h1 { font-size:22px; margin:6px 0 2px; }
  .sub { color:var(--muted); margin:0 0 18px; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:14px;
          padding:16px; margin-bottom:14px; }
  .card h2 { font-size:16px; margin:0 0 12px; display:flex; align-items:center; gap:8px; }
  .step { background:var(--accent); color:var(--accent-ink); width:22px; height:22px; border-radius:50%;
          font-size:12px; display:inline-flex; align-items:center; justify-content:center; }
  label { display:block; font-size:12px; color:var(--muted); margin:0 0 3px; }
  input, select { width:100%; padding:9px 10px; border:1px solid var(--line); border-radius:9px;
                  background:var(--bg); color:var(--ink); font:inherit; }
  input:focus, select:focus { outline:2px solid var(--accent); outline-offset:-1px; }
  .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(130px,1fr)); gap:10px; }
  .row { display:flex; gap:8px; align-items:flex-end; }
  .row > .grow { flex:1; }
  button { padding:9px 14px; border:0; border-radius:9px; background:var(--accent); color:var(--accent-ink);
           font:inherit; font-weight:600; cursor:pointer; white-space:nowrap; }
  button.ghost { background:transparent; color:var(--accent); border:1px solid var(--line); }
  button.small { padding:4px 9px; font-size:12px; }
  button:disabled { opacity:.5; cursor:default; }
  .msg { margin-top:10px; padding:9px 11px; border-radius:9px; background:var(--soft); font-size:14px; }
  .msg.err { background:rgba(194,64,47,.12); color:var(--over); }
  .hidden { display:none; }
  .food-name { font-size:17px; font-weight:700; }
  .meta { color:var(--muted); font-size:13px; }
  .chips { display:flex; flex-wrap:wrap; gap:6px; margin:8px 0 12px; }
  .chip { background:var(--soft); border-radius:99px; padding:3px 10px; font-size:13px; }
  .nutri { margin:12px 0; }
  .nutri .top { display:flex; justify-content:space-between; gap:8px; font-size:14px; }
  .nutri .top b { font-weight:600; }
  .nutri .rem { font-size:12px; color:var(--muted); }
  .track { height:9px; border-radius:99px; background:var(--track); overflow:hidden; margin:5px 0 3px; }
  .fill { height:100%; background:var(--accent); border-radius:99px; transition:width .4s; }
  .fill.warn { background:var(--warn); } .fill.over { background:var(--over); }
  .rem.over { color:var(--over); font-weight:600; }
  .tag { font-size:11px; padding:1px 7px; border-radius:99px; border:1px solid var(--line); color:var(--muted); margin-left:6px; }
  .meal { display:flex; justify-content:space-between; align-items:center; gap:8px;
          padding:8px 0; border-top:1px solid var(--line); font-size:14px; }
  .meal:first-child { border-top:0; }
  .empty { color:var(--muted); font-size:14px; }
  .hint { font-size:12px; color:var(--muted); margin-top:4px; }
  .btnrow { display:flex; gap:8px; flex-wrap:wrap; }
  .scan { margin-top:12px; }
  .scanframe { position:relative; border-radius:10px; overflow:hidden; background:#000; }
  .scan video { display:block; width:100%; max-height:340px; object-fit:cover; }
  .scanline { position:absolute; left:8%; right:8%; top:50%; height:2px;
              background:rgba(255,90,70,.9); box-shadow:0 0 8px rgba(255,90,70,.9); pointer-events:none; }
  .datebar { display:flex; gap:8px; align-items:center; margin:0 0 12px; }
  .datebar input { flex:1; width:auto; }
  .chartbox { position:relative; height:260px; }
</style>
</head>
<body>
<div class="wrap">
  <h1>맞춤 영양성분 체크기</h1>
  <p class="sub">바코드로 식품을 찾고, 오늘 앞으로 더 먹어도 되는 영양소를 확인하세요.</p>

  <!-- 1. 사용자 -->
  <section class="card" id="userCard">
    <h2><span class="step">1</span>내 정보와 목표</h2>
    <div class="meta" id="whoami" style="margin:-4px 0 10px"></div>
    <div class="grid">
      <div><label for="uName">이름</label><input id="uName" placeholder="이름"></div>
      <div><label for="uSex">성별</label>
        <select id="uSex"><option value="male">남성</option><option value="female">여성</option></select></div>
      <div><label for="uAge">나이</label><input id="uAge" type="number" min="10" max="100" placeholder="25"></div>
      <div><label for="uHeight">키 (cm)</label><input id="uHeight" type="number" placeholder="175"></div>
      <div><label for="uWeight">몸무게 (kg)</label><input id="uWeight" type="number" placeholder="70"></div>
      <div><label for="uActivity">활동량</label>
        <select id="uActivity">
          <option value="sedentary">거의 안 움직임</option><option value="light" selected>가벼운 활동</option>
          <option value="moderate">보통 활동</option><option value="active">매우 활동적</option></select></div>
      <div><label for="uGoal">목표</label>
        <select id="uGoal">
          <option value="diet">다이어트</option><option value="maintain" selected>유지</option>
          <option value="bulk">벌크업</option></select></div>
      <div id="pinWrap"><label for="uPin">PIN (숫자 4~6자리)</label>
        <input id="uPin" type="password" inputmode="numeric" maxlength="6" autocomplete="current-password" placeholder="••••"></div>
    </div>
    <div class="hint" id="authHint">이미 가입했다면 <b>이름과 PIN만</b> 넣고 로그인하세요. 처음이면 정보를 모두 넣고 <b>가입하기</b>를 누르세요. 다른 기기에서도 같은 이름과 PIN으로 로그인하면 기록이 이어져요.</div>
    <div class="row" style="margin-top:12px">
      <button id="loginBtn">로그인</button>
      <button class="ghost" id="signupBtn">가입하기</button>
      <button id="saveUser">정보 저장</button>
      <button class="ghost" id="logoutBtn">로그아웃</button>
    </div>
    <div id="userMsg" class="msg hidden"></div>
  </section>

  <!-- 2. 식품 조회 -->
  <section class="card">
    <h2><span class="step">2</span>바코드로 식품 찾기</h2>
    <div class="row">
      <div class="grow"><label for="barcode">바코드 번호 (숫자)</label>
        <input id="barcode" inputmode="numeric" placeholder="예: 8801073211520"></div>
      <button id="lookup">조회</button>
    </div>
    <div class="btnrow" style="margin-top:10px">
      <button class="ghost" id="scanBtn">📷 카메라로 바코드 스캔</button>
    </div>
    <div id="scanBox" class="scan hidden">
      <div class="scanframe">
        <video id="scanVideo" playsinline muted autoplay></video>
        <div class="scanline"></div>
      </div>
      <div class="row" style="margin-top:8px">
        <div class="meta grow" id="scanHint">바코드를 화면 가운데 선에 맞춰 주세요.</div>
        <button class="ghost small" id="scanStop">닫기</button>
      </div>
    </div>
    <div id="lookupMsg" class="msg hidden"></div>

    <!-- 조회 결과 -->
    <div id="foodBox" class="hidden" style="margin-top:14px">
      <div class="food-name" id="fName"></div>
      <div class="meta" id="fMeta"></div>
      <div class="chips" id="fChips"></div>
      <div class="row">
        <div style="width:130px"><label for="servings">먹은 개수</label>
          <input id="servings" type="number" min="0.1" step="0.5" value="1"></div>
        <button id="addMeal">오늘 먹은 것으로 기록</button>
      </div>
    </div>

    <!-- API에 없을 때: 사진(OCR) 또는 직접 입력 -->
    <div id="regBox" class="hidden" style="margin-top:14px">
      <div class="meta" style="margin-bottom:8px">영양성분표를 찍거나 사진을 고르면 글자를 읽어 채워 줍니다. 읽은 값은 꼭 확인하고 고쳐 주세요.</div>
      <div class="btnrow">
        <button id="shootBtn">📷 성분표 촬영</button>
        <button class="ghost" id="albumBtn">앨범에서 선택</button>
      </div>
      <input id="photoCam" type="file" accept="image/*" capture="environment" class="hidden">
      <input id="photoFile" type="file" accept="image/*" class="hidden">
      <div id="ocrMsg" class="msg hidden"></div>
      <div class="grid" style="margin-top:12px">
        <div style="grid-column:1/-1"><label for="rName">제품명 *</label><input id="rName"></div>
        <div style="grid-column:1/-1"><label for="rServing">기준 (예: 1캔(355ml))</label><input id="rServing"></div>
        <div><label for="rCal">열량 kcal *</label><input id="rCal" type="number" step="any" min="0"></div>
        <div><label for="rCarb">탄수화물 g</label><input id="rCarb" type="number" step="any" min="0"></div>
        <div><label for="rProt">단백질 g</label><input id="rProt" type="number" step="any" min="0"></div>
        <div><label for="rFat">지방 g</label><input id="rFat" type="number" step="any" min="0"></div>
        <div><label for="rSugar">당류 g</label><input id="rSugar" type="number" step="any" min="0"></div>
        <div><label for="rNa">나트륨 mg</label><input id="rNa" type="number" step="any" min="0"></div>
      </div>
      <div class="hint">영양성분은 포장지에 적힌 기준(1회 제공량 또는 총 내용량) 그대로, 1개를 먹었을 때의 값으로 입력하세요.</div>
      <div class="row" style="margin-top:12px">
        <div style="width:130px"><label for="rServings">먹은 개수</label>
          <input id="rServings" type="number" min="0.1" step="0.5" value="1"></div>
        <button id="saveFood">저장하고 오늘 기록에 추가</button>
      </div>
    </div>
  </section>

  <!-- 3. 오늘 현황 -->
  <section class="card">
    <h2><span class="step">3</span>영양 현황 <span class="meta" id="todayLabel"></span></h2>
    <div class="datebar">
      <button class="ghost small" id="prevDay" aria-label="전날">◀</button>
      <input type="date" id="viewDateInput" aria-label="날짜">
      <button class="ghost small" id="nextDay" aria-label="다음날">▶</button>
      <button class="ghost small" id="todayBtn">오늘</button>
    </div>
    <div id="summary"><div class="empty">먼저 내 정보를 저장하세요.</div></div>
    <h2 style="margin-top:18px;font-size:14px">이날 먹은 것</h2>
    <div id="meals"><div class="empty">아직 기록이 없습니다.</div></div>
  </section>

  <!-- 4. 차트 -->
  <section class="card">
    <h2><span class="step">4</span>한눈에 보기</h2>
    <div class="meta" style="margin-bottom:6px">목표(상한) 대비 섭취율 — 점선이 100%</div>
    <div class="chartbox"><canvas id="pctChart"></canvas></div>
    <div class="meta" style="margin:18px 0 6px">최근 7일 열량 (막대: 섭취, 점선: 목표)</div>
    <div class="chartbox"><canvas id="histChart"></canvas></div>
  </section>
</div>

<script src="/vendor/zxing.min.js"></script>
<script src="/vendor/chart.umd.js"></script>
<script>
const FOOD = "/api/food", NUT = "/api/nutrition";
const $ = (id) => document.getElementById(id);
const LABELS = {
  calories:["열량","kcal"], carbs_g:["탄수화물","g"], protein_g:["단백질","g"],
  fat_g:["지방","g"], sugar_g:["당류","g"], sodium_mg:["나트륨","mg"]
};
const FIELD_KO = { pin: "PIN(숫자 4~6자리)", name: "이름", age: "나이", height_cm: "키", weight_kg: "몸무게" };
let userId = null;
let userName = "";
let ocrUsed = false;
let currentBarcode = "";
const todayKST = () => new Date().toLocaleDateString("sv-SE", { timeZone: "Asia/Seoul" });
function addDays(s, n) {
  const d = new Date(s + "T00:00:00Z"); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10);
}
let viewDate = todayKST();
let refreshToken = 0;

try { userId = localStorage.getItem("nc_user_id"); } catch (e) {}

function el(tag, props = {}, ...kids) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") n.className = v; else if (k === "text") n.textContent = v; else n[k] = v;
  }
  kids.forEach((c) => n.append(c));
  return n;
}
function show(id, text, isErr = false) {
  const m = $(id); m.textContent = text; m.className = "msg" + (isErr ? " err" : "");
}
function hide(id) { $(id).className = "msg hidden"; }
const fmt = (n) => (Math.round(n * 10) / 10).toLocaleString("ko-KR");

async function api(url, opts) {
  try {
    const r = await fetch(url, opts);
    let data = null;
    try { data = await r.json(); } catch (e) {}
    return { ok: r.ok, status: r.status, data };
  } catch (e) {
    return { ok: false, status: 0, data: { detail: "서버에 연결할 수 없습니다." } };
  }
}
const detailOf = (r) => {
  const d = r.data && (r.data.detail || r.data.message);
  if (Array.isArray(d)) return "입력값을 확인해 주세요: " + d.map((x) => FIELD_KO[x.loc.slice(-1)[0]] || x.loc.slice(-1)[0]).join(", ");
  return d || "알 수 없는 오류가 발생했습니다.";
};
const jsonOpts = (method, body) => ({ method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });

/* ---------------- 가입 / 로그인 (이름 + PIN) ---------------- */
function fillUserForm(u) {
  userName = u.name;
  $("uName").value = u.name; $("uSex").value = u.sex; $("uAge").value = u.age;
  $("uHeight").value = u.height_cm; $("uWeight").value = u.weight_kg;
  $("uActivity").value = u.activity_level; $("uGoal").value = u.goal;
}
function syncAuthUi() {
  const on = !!userId;
  for (const id of ["pinWrap", "loginBtn", "signupBtn", "authHint"]) $(id).classList.toggle("hidden", on);
  for (const id of ["saveUser", "logoutBtn"]) $(id).classList.toggle("hidden", !on);
  $("whoami").textContent = on ? `${userName}님으로 로그인되어 있어요.` : "로그인하거나 새로 가입해 주세요.";
}
function readProfile() {
  return {
    name: $("uName").value.trim(), sex: $("uSex").value, age: +$("uAge").value,
    height_cm: +$("uHeight").value, weight_kg: +$("uWeight").value,
    activity_level: $("uActivity").value, goal: $("uGoal").value,
  };
}
function afterAuth(r, msg) {
  userId = String(r.data.user.id);
  try { localStorage.setItem("nc_user_id", userId); } catch (e) {}
  fillUserForm(r.data.user); $("uPin").value = "";
  syncAuthUi(); show("userMsg", msg); viewDate = todayKST(); refresh();
}
async function login() {
  const name = $("uName").value.trim(), pin = $("uPin").value.trim();
  if (!name || !pin) return show("userMsg", "이름과 PIN을 입력해 주세요.", true);
  const r = await api(`${NUT}/auth/login`, jsonOpts("POST", { name, pin }));
  if (!r.ok) return show("userMsg", detailOf(r), true);
  afterAuth(r, `${r.data.user.name}님, 다시 만나서 반가워요.`);
}
async function signup() {
  const body = { ...readProfile(), pin: $("uPin").value.trim() };
  if (!body.name) return show("userMsg", "이름을 입력해 주세요.", true);
  if (!/^\d{4,6}$/.test(body.pin)) return show("userMsg", "PIN은 숫자 4~6자리로 정해 주세요.", true);
  const r = await api(`${NUT}/auth/signup`, jsonOpts("POST", body));
  if (!r.ok) return show("userMsg", detailOf(r), true);
  afterAuth(r, "가입했어요. 하루 목표가 계산되었어요.");
}
async function saveUser() {
  const body = readProfile();
  if (!body.name) return show("userMsg", "이름을 입력해 주세요.", true);
  const r = await api(`${NUT}/users/${userId}`, jsonOpts("PUT", body));
  if (!r.ok) return show("userMsg", detailOf(r), true);
  userName = r.data.user.name; syncAuthUi();
  show("userMsg", "저장했어요. 하루 목표를 다시 계산했어요."); refresh();
}
function logout() {
  userId = null; userName = "";
  try { localStorage.removeItem("nc_user_id"); } catch (e) {}
  ["uName", "uAge", "uHeight", "uWeight", "uPin"].forEach((i) => ($(i).value = ""));
  hide("userMsg"); resetFoodPanels(); syncAuthUi(); refresh();
}

/* ---------------- 영양 현황 ---------------- */
function syncDateUi() {
  const isToday = viewDate === todayKST();
  $("viewDateInput").value = viewDate; $("viewDateInput").max = todayKST();
  $("nextDay").disabled = isToday;
  const when = isToday ? "오늘" : viewDate;
  $("addMeal").textContent = `${when} 먹은 것으로 기록`;
  $("saveFood").textContent = `저장하고 ${when} 기록에 추가`;
}
function setViewDate(d) {
  if (!d) return;
  if (d > todayKST()) d = todayKST();
  viewDate = d; syncDateUi(); refresh();
}

async function refresh() {
  syncDateUi();
  const token = ++refreshToken;
  if (!userId) {
    $("summary").replaceChildren(el("div", { class: "empty", text: "먼저 내 정보를 저장하세요." }));
    $("meals").replaceChildren(el("div", { class: "empty", text: "아직 기록이 없습니다." }));
    $("todayLabel").textContent = "";
    drawPct(null); drawHistory([], [], []);
    return;
  }
  const d = viewDate;
  const [s, m] = await Promise.all([api(`${NUT}/users/${userId}/summary?date=${d}`), api(`${NUT}/users/${userId}/meals?date=${d}`)]);
  if (token !== refreshToken) return;
  if (s.status === 404) { logout(); return show("userMsg", "저장된 사용자 정보를 찾지 못했어요. 다시 로그인해 주세요.", true); }
  if (!s.ok) return;
  $("todayLabel").textContent = d === todayKST() ? "(오늘)" : `(${d})`;

  const box = el("div");
  for (const [key, n] of Object.entries(s.data.nutrients)) {
    const [label, unit] = LABELS[key];
    const isLimit = n.kind === "limit";
    const pct = n.target ? (n.consumed / n.target) * 100 : 0;
    const cls = isLimit ? (pct >= 100 ? "over" : pct >= 80 ? "warn" : "") : "";
    let remText, remCls = "rem";
    if (isLimit) {
      if (n.remaining < 0) { remText = `상한을 ${fmt(-n.remaining)}${unit} 넘었어요`; remCls += " over"; }
      else remText = `앞으로 ${fmt(n.remaining)}${unit}까지 먹어도 돼요`;
    } else {
      remText = n.remaining > 0 ? `앞으로 ${fmt(n.remaining)}${unit} 더 먹어야 해요` : "목표를 채웠어요";
    }
    box.append(el("div", { class: "nutri" },
      el("div", { class: "top" },
        el("span", {}, el("b", { text: label }), el("span", { class: "tag", text: isLimit ? "상한" : "목표" })),
        el("span", { text: `${fmt(n.consumed)} / ${fmt(n.target)} ${unit}` })),
      el("div", { class: "track" }, el("div", { class: "fill " + cls, style: `width:${Math.min(pct, 100)}%` })),
      el("div", { class: remCls, text: remText })));
  }
  $("summary").replaceChildren(box);
  drawPct(s.data.nutrients);

  const list = m.ok ? m.data.meals : [];
  if (!list.length) $("meals").replaceChildren(el("div", { class: "empty", text: "이 날은 기록이 없습니다." }));
  else $("meals").replaceChildren(...list.map((x) => {
    const del = el("button", { class: "ghost small", text: "삭제" });
    del.onclick = async () => { await api(`${NUT}/meals/${x.id}`, { method: "DELETE" }); refresh(); };
    return el("div", { class: "meal" },
      el("span", { text: `${x.name} × ${fmt(x.servings)}  ·  ${fmt(x.calories)} kcal` }), del);
  }));
  loadHistory(token);
}

/* ---------------- 차트 (Chart.js) ---------------- */
let pctChart = null, histChart = null;
const css = (v) => getComputedStyle(document.documentElement).getPropertyValue(v).trim();
function chartBase() {
  Chart.defaults.color = css("--muted");
  Chart.defaults.font.family = getComputedStyle(document.body).fontFamily;
  Chart.defaults.borderColor = css("--line");
}
function drawPct(nutrients) {
  if (!window.Chart) return;
  if (pctChart) { pctChart.destroy(); pctChart = null; }
  if (!nutrients) return;
  chartBase();
  const keys = Object.keys(nutrients);
  const pcts = keys.map((k) => nutrients[k].target ? Math.round((nutrients[k].consumed / nutrients[k].target) * 100) : 0);
  const colors = keys.map((k, i) => {
    if (nutrients[k].kind === "limit") return pcts[i] >= 100 ? css("--over") : pcts[i] >= 80 ? css("--warn") : css("--accent");
    return css("--accent");
  });
  const line100 = { id: "line100", afterDatasetsDraw(c) {
    const x = c.scales.x.getPixelForValue(100), a = c.chartArea, g = c.ctx;
    g.save(); g.strokeStyle = css("--muted"); g.setLineDash([5, 4]); g.lineWidth = 1.5;
    g.beginPath(); g.moveTo(x, a.top); g.lineTo(x, a.bottom); g.stroke(); g.restore();
  } };
  pctChart = new Chart($("pctChart"), {
    type: "bar",
    data: { labels: keys.map((k) => LABELS[k][0]),
            datasets: [{ data: pcts, backgroundColor: colors, borderRadius: 6, maxBarThickness: 26 }] },
    options: {
      indexAxis: "y", responsive: true, maintainAspectRatio: false, animation: { duration: 400 },
      scales: { x: { min: 0, suggestedMax: Math.max(120, Math.max(...pcts) + 10), ticks: { callback: (v) => v + "%" } },
                y: { grid: { display: false } } },
      plugins: { legend: { display: false },
        tooltip: { callbacks: { label: (ctx) => {
          const n = nutrients[keys[ctx.dataIndex]], u = LABELS[keys[ctx.dataIndex]][1];
          return `${ctx.parsed.x}%  (${fmt(n.consumed)} / ${fmt(n.target)} ${u})`; } } } },
    },
    plugins: [line100],
  });
}
function drawHistory(days, eaten, target) {
  if (!window.Chart) return;
  if (histChart) { histChart.destroy(); histChart = null; }
  if (!days.length) return;
  chartBase();
  const bar = eaten.map((v, i) => (target[i] && v > target[i] * 1.1 ? css("--warn") : css("--accent")));
  histChart = new Chart($("histChart"), {
    data: { labels: days.map((d) => `${+d.slice(5, 7)}/${+d.slice(8, 10)}`),
      datasets: [
        { type: "bar", label: "섭취", data: eaten, backgroundColor: bar, borderRadius: 6, maxBarThickness: 34 },
        { type: "line", label: "목표", data: target, borderColor: css("--muted"), borderDash: [5, 4],
          pointRadius: 0, borderWidth: 2, fill: false },
      ] },
    options: { responsive: true, maintainAspectRatio: false, animation: { duration: 400 },
      scales: { y: { beginAtZero: true, ticks: { callback: (v) => v + " kcal" } }, x: { grid: { display: false } } },
      plugins: { legend: { display: true, labels: { boxWidth: 12 } } } },
  });
}
async function loadHistory(token) {
  const days = []; for (let i = 6; i >= 0; i--) days.push(addDays(viewDate, -i));
  const rs = await Promise.all(days.map((d) => api(`${NUT}/users/${userId}/summary?date=${d}`)));
  if (token !== refreshToken) return;
  const eaten = rs.map((r) => (r.ok ? Math.round(r.data.nutrients.calories.consumed) : 0));
  const target = rs.map((r) => (r.ok ? Math.round(r.data.nutrients.calories.target) : null));
  drawHistory(days, eaten, target);
}

/* ---------------- 식품 조회 ---------------- */
function resetFoodPanels() { $("foodBox").className = "hidden"; $("regBox").className = "hidden"; hide("ocrMsg"); }

async function lookup() {
  const code = $("barcode").value.replace(/\s|-/g, "");
  stopScan(); resetFoodPanels();
  if (!/^\d{6,20}$/.test(code)) return show("lookupMsg", "바코드는 숫자 6~20자리로 입력해 주세요.", true);
  currentBarcode = code;
  show("lookupMsg", "조회 중입니다…");
  const r = await api(`${FOOD}/lookup/${code}`);
  if (r.ok) {
    const f = r.data.food;
    hide("lookupMsg");
    $("fName").textContent = f.name;
    $("fMeta").textContent = [f.brand, f.serving_desc, r.data.from === "db" ? "저장된 정보" : "외부 API에서 가져옴"].filter(Boolean).join(" · ");
    $("fChips").replaceChildren(...[["calories"],["carbs_g"],["protein_g"],["fat_g"],["sugar_g"],["sodium_mg"]]
      .map(([k]) => el("span", { class: "chip", text: `${LABELS[k][0]} ${fmt(f[k])}${LABELS[k][1]}` })));
    $("foodBox").className = ""; $("servings").value = 1;
  } else if (r.status === 404 && r.data && r.data.need_ocr) {
    show("lookupMsg", "외부 API에 없는 제품이에요. 영양성분표 사진을 올리거나 직접 입력해 등록해 주세요.");
    ocrUsed = false;
    ["rName","rServing","rCal","rCarb","rProt","rFat","rSugar","rNa"].forEach((i) => ($(i).value = ""));
    $("photoCam").value = ""; $("photoFile").value = ""; $("regBox").className = "";
  } else {
    show("lookupMsg", detailOf(r), true);
  }
}

async function addMeal(barcode, servings) {
  if (!userId) { show("lookupMsg", "먼저 위에서 내 정보를 저장해 주세요.", true); return false; }
  const r = await api(`${NUT}/users/${userId}/meals`, jsonOpts("POST", { barcode, servings, date: viewDate }));
  if (!r.ok) { show("lookupMsg", detailOf(r), true); return false; }
  return true;
}

function applyDraft(data) {
  const d = data.draft, set = (id, v) => { if (v !== null && v !== undefined) $(id).value = v; };
  set("rServing", d.serving_desc); set("rCal", d.calories); set("rCarb", d.carbs_g);
  set("rProt", d.protein_g); set("rFat", d.fat_g); set("rSugar", d.sugar_g); set("rNa", d.sodium_mg);
  ocrUsed = true;
  const miss = (data.missing || []).map((k) => LABELS[k][0]);
  show("ocrMsg", miss.length ? `못 읽은 항목: ${miss.join(", ")} — 직접 입력해 주세요. 읽은 값도 꼭 확인하세요.`
                             : "다 읽었어요. 포장지와 같은지 확인해 주세요.", miss.length > 0);
}

/* 폰 사진은 용량이 커서 올리기 전에 줄입니다 (긴 변 2000px, JPEG) */
async function shrink(file, max = 2000) {
  if (!file.type.startsWith("image/") || file.type === "image/gif") return file;
  try {
    const bmp = await createImageBitmap(file, { imageOrientation: "from-image" });
    const sc = Math.min(1, max / Math.max(bmp.width, bmp.height));
    if (sc === 1 && file.size < 3 * 1024 * 1024) return file;
    const c = document.createElement("canvas");
    c.width = Math.round(bmp.width * sc); c.height = Math.round(bmp.height * sc);
    c.getContext("2d").drawImage(bmp, 0, 0, c.width, c.height);
    const blob = await new Promise((res) => c.toBlob(res, "image/jpeg", 0.88));
    return blob ? new File([blob], "label.jpg", { type: "image/jpeg" }) : file;
  } catch (e) { return file; }
}

function setPhotoBusy(b) { $("shootBtn").disabled = b; $("albumBtn").disabled = b; }

async function runOcr(file) {
  if (!file) return;
  setPhotoBusy(true);
  show("ocrMsg", "사진을 준비하는 중입니다…");
  const small = await shrink(file);
  show("ocrMsg", "사진을 올리는 중입니다…");
  const fd = new FormData(); fd.append("barcode", currentBarcode); fd.append("image", small, small.name || "label.jpg");
  const r = await api(`${FOOD}/ocr/jobs`, { method: "POST", body: fd });
  if (!r.ok) { setPhotoBusy(false); return show("ocrMsg", detailOf(r), true); }

  const jobId = r.data.job_id, started = Date.now();
  while (Date.now() - started < 90000) {
    await new Promise((res) => setTimeout(res, 2000));
    const s = await api(`${FOOD}/ocr/jobs/${jobId}`);
    if (!s.ok) continue;
    if (s.data.status === "done") { setPhotoBusy(false); return applyDraft(s.data); }
    if (s.data.status === "failed") {
      setPhotoBusy(false);
      return show("ocrMsg", `사진을 읽지 못했어요. 아래에 직접 입력해 주세요.${s.data.error ? " (" + s.data.error + ")" : ""}`, true);
    }
    show("ocrMsg", s.data.status === "processing" ? "사진을 분석하고 있어요…" : "접수됐어요. 차례를 기다리는 중이에요…");
  }
  setPhotoBusy(false);
  show("ocrMsg", "시간이 오래 걸리고 있어요. 잠시 후 다시 시도하거나 직접 입력해 주세요.", true);
}

/* ---------------- 카메라 바코드 스캔 (ZXing) ---------------- */
let reader = null;
function stopScan() {
  if (reader) { try { reader.reset(); } catch (e) {} reader = null; }
  $("scanBox").className = "scan hidden";
}
function scanError(e) {
  const n = e && e.name;
  if (n === "NotAllowedError" || n === "SecurityError") return "카메라 사용이 허용되지 않았어요. 주소창의 자물쇠 아이콘에서 카메라를 허용한 뒤 다시 눌러 주세요. 번호를 직접 입력해도 돼요.";
  if (n === "NotFoundError" || n === "OverconstrainedError") return "사용할 수 있는 카메라를 찾지 못했어요. 번호를 직접 입력해 주세요.";
  if (n === "NotReadableError") return "다른 앱이 카메라를 쓰고 있는 것 같아요. 닫고 다시 시도해 주세요.";
  return "카메라를 켜지 못했어요. 번호를 직접 입력해 주세요.";
}
async function startScan() {
  if (!window.ZXing) return show("lookupMsg", "스캐너를 불러오지 못했어요. 번호를 직접 입력해 주세요.", true);
  if (!window.isSecureContext || !navigator.mediaDevices || !navigator.mediaDevices.getUserMedia)
    return show("lookupMsg", "카메라는 https 주소(또는 localhost)에서만 쓸 수 있어요. 번호를 직접 입력해 주세요.", true);
  stopScan(); resetFoodPanels(); hide("lookupMsg");
  $("scanHint").textContent = "카메라를 켜는 중…";
  $("scanBox").className = "scan";
  const Z = window.ZXing, hints = new Map();
  hints.set(Z.DecodeHintType.POSSIBLE_FORMATS, [Z.BarcodeFormat.EAN_13, Z.BarcodeFormat.EAN_8, Z.BarcodeFormat.UPC_A, Z.BarcodeFormat.UPC_E]);
  const rd = new Z.BrowserMultiFormatReader(hints, 250);
  reader = rd;
  try {
    await rd.decodeFromConstraints(
      { video: { facingMode: { ideal: "environment" }, width: { ideal: 1280 }, height: { ideal: 720 } } },
      "scanVideo",
      (result) => {
        if (!result || reader !== rd) return;
        const code = result.getText();
        if (navigator.vibrate) navigator.vibrate(80);
        stopScan(); $("barcode").value = code; lookup();
      });
    if (reader === rd) $("scanHint").textContent = "바코드를 화면 가운데 선에 맞춰 주세요.";
  } catch (e) {
    stopScan(); show("lookupMsg", scanError(e), true);
  }
}

async function saveFood() {
  const num = (id) => ($(id).value === "" ? 0 : +$(id).value);
  const name = $("rName").value.trim();
  if (!name) return show("ocrMsg", "제품명을 입력해 주세요.", true);
  if ($("rCal").value === "") return show("ocrMsg", "열량을 입력해 주세요.", true);
  const body = {
    barcode: currentBarcode, name, serving_desc: $("rServing").value.trim() || null,
    calories: num("rCal"), carbs_g: num("rCarb"), protein_g: num("rProt"), fat_g: num("rFat"),
    sugar_g: num("rSugar"), sodium_mg: num("rNa"), source: ocrUsed ? "ocr" : "manual",
  };
  const r = await api(`${FOOD}/foods`, jsonOpts("POST", body));
  if (!r.ok) return show("ocrMsg", detailOf(r), true);
  if (!(await addMeal(currentBarcode, +$("rServings").value || 1))) return;
  resetFoodPanels(); show("lookupMsg", `'${name}'을(를) 저장하고 기록에 추가했어요.`);
  $("barcode").value = ""; refresh();
}

$("saveUser").onclick = saveUser;
$("loginBtn").onclick = login;
$("signupBtn").onclick = signup;
$("logoutBtn").onclick = logout;
$("uPin").addEventListener("keydown", (e) => { if (e.key === "Enter") login(); });
$("lookup").onclick = lookup;
$("barcode").addEventListener("keydown", (e) => { if (e.key === "Enter") lookup(); });
$("scanBtn").onclick = startScan;
$("scanStop").onclick = stopScan;
window.addEventListener("pagehide", stopScan);
$("shootBtn").onclick = () => $("photoCam").click();
$("albumBtn").onclick = () => $("photoFile").click();
for (const id of ["photoCam", "photoFile"]) {
  $(id).addEventListener("change", (e) => { const f = e.target.files[0]; e.target.value = ""; runOcr(f); });
}
$("prevDay").onclick = () => setViewDate(addDays(viewDate, -1));
$("nextDay").onclick = () => setViewDate(addDays(viewDate, 1));
$("todayBtn").onclick = () => setViewDate(todayKST());
$("viewDateInput").addEventListener("change", (e) => setViewDate(e.target.value));
$("saveFood").onclick = saveFood;
$("addMeal").onclick = async () => {
  if (await addMeal(currentBarcode, +$("servings").value || 1)) {
    resetFoodPanels(); show("lookupMsg", "기록에 추가했어요."); $("barcode").value = ""; refresh();
  }
};

(async () => {
  if (userId) {
    const r = await api(`${NUT}/users/${userId}`);
    if (r.ok) fillUserForm(r.data.user); else { userId = null; }
  }
  syncAuthUi();
  refresh();
})();
</script>
</body>
</html>
EOF

echo
echo "완료. 로컬에서 다시 빌드하세요:"
echo "  sudo docker compose up -d --build nutrition_service gateway"
echo "그다음 http://localhost:8000 에서 Ctrl+Shift+R"
