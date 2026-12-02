#!/usr/bin/env bash
# 맞춤 영양성분 체크기 - 초기 뼈대 생성 스크립트
# 사용법: cd /home/user/nutrition-cloud && bash setup.sh
set -e

mkdir -p food_service/app nutrition_service/app gateway/app gateway/static data functions .github/workflows
touch data/.gitkeep functions/.gitkeep .github/workflows/.gitkeep
touch food_service/app/__init__.py nutrition_service/app/__init__.py gateway/app/__init__.py

# ---------------------------------------------------------------
# food_service (바코드 조회, OCR, 식품 DB)
# ---------------------------------------------------------------
cat > food_service/app/main.py <<'EOF'
import os

import psycopg2
from fastapi import FastAPI, HTTPException

app = FastAPI(title="Food Service")


@app.get("/health")
def health():
    return {"service": "food_service", "status": "ok"}


@app.get("/health/db")
def health_db():
    try:
        conn = psycopg2.connect(os.environ["DATABASE_URL"], connect_timeout=3)
        conn.close()
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"DB 연결 실패: {e}")
    return {"service": "food_service", "db": "ok"}
EOF

cat > food_service/requirements.txt <<'EOF'
fastapi==0.115.*
uvicorn[standard]==0.30.*
psycopg2-binary==2.9.*
httpx==0.27.*
EOF

# ---------------------------------------------------------------
# nutrition_service (사용자 목표, 식단 기록, 영양 계산)
# ---------------------------------------------------------------
cat > nutrition_service/app/main.py <<'EOF'
import os

import psycopg2
from fastapi import FastAPI, HTTPException

app = FastAPI(title="Nutrition Service")


@app.get("/health")
def health():
    return {"service": "nutrition_service", "status": "ok"}


@app.get("/health/db")
def health_db():
    try:
        conn = psycopg2.connect(os.environ["DATABASE_URL"], connect_timeout=3)
        conn.close()
    except Exception as e:
        raise HTTPException(status_code=503, detail=f"DB 연결 실패: {e}")
    return {"service": "nutrition_service", "db": "ok"}
EOF

cp food_service/requirements.txt nutrition_service/requirements.txt

# ---------------------------------------------------------------
# gateway (웹 화면 + 서비스 연결)
# ---------------------------------------------------------------
cat > gateway/app/main.py <<'EOF'
import os

import httpx
from fastapi import FastAPI
from fastapi.staticfiles import StaticFiles

FOOD_URL = os.environ.get("FOOD_SERVICE_URL", "http://food_service:8000")
NUTRITION_URL = os.environ.get("NUTRITION_SERVICE_URL", "http://nutrition_service:8000")

app = FastAPI(title="Gateway")


@app.get("/health")
def health():
    return {"service": "gateway", "status": "ok"}


@app.get("/health/all")
async def health_all():
    """gateway가 두 서비스에 실제로 연결되는지 확인"""
    result = {}
    async with httpx.AsyncClient(timeout=3) as client:
        for name, url in (("food_service", FOOD_URL), ("nutrition_service", NUTRITION_URL)):
            try:
                r = await client.get(f"{url}/health")
                result[name] = r.json()
            except Exception as e:
                result[name] = {"status": "error", "detail": str(e)}
    return result


# 반드시 API 라우트 뒤에 마운트
app.mount("/", StaticFiles(directory="static", html=True), name="static")
EOF

cp food_service/requirements.txt gateway/requirements.txt

cat > gateway/static/index.html <<'EOF'
<!doctype html>
<html lang="ko">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>맞춤 영양성분 체크기</title>
</head>
<body>
  <h1>맞춤 영양성분 체크기</h1>
  <p>준비 중입니다.</p>
  <p><a href="/health/all">서비스 연결 상태 확인</a></p>
</body>
</html>
EOF

# ---------------------------------------------------------------
# Dockerfile (3개 서비스 공통 형태)
# ---------------------------------------------------------------
for svc in food_service nutrition_service gateway; do
cat > $svc/Dockerfile <<'EOF'
FROM python:3.10-slim
WORKDIR /code
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app ./app
EXPOSE 8000
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
EOF
done

# gateway는 static 폴더도 이미지에 포함
sed -i 's#^COPY app ./app#COPY app ./app\nCOPY static ./static#' gateway/Dockerfile

# ---------------------------------------------------------------
# docker-compose.yml
# ---------------------------------------------------------------
cat > docker-compose.yml <<'EOF'
# 로컬 개발용. 비밀번호는 개발용 값이며 Azure에서는 Key Vault로 관리한다.
services:
  db:
    image: postgres:15
    environment:
      POSTGRES_USER: nutrition
      POSTGRES_PASSWORD: nutrition_pw
      POSTGRES_DB: nutrition
    volumes:
      - pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U nutrition -d nutrition"]
      interval: 5s
      timeout: 3s
      retries: 10

  food_service:
    build: ./food_service
    environment:
      DATABASE_URL: postgresql://nutrition:nutrition_pw@db:5432/nutrition
    ports:
      - "8001:8000"
    depends_on:
      db:
        condition: service_healthy

  nutrition_service:
    build: ./nutrition_service
    environment:
      DATABASE_URL: postgresql://nutrition:nutrition_pw@db:5432/nutrition
    ports:
      - "8002:8000"
    depends_on:
      db:
        condition: service_healthy

  gateway:
    build: ./gateway
    environment:
      FOOD_SERVICE_URL: http://food_service:8000
      NUTRITION_SERVICE_URL: http://nutrition_service:8000
    ports:
      - "8000:8000"
    depends_on:
      - food_service
      - nutrition_service

volumes:
  pgdata:
EOF

# ---------------------------------------------------------------
# 기타 파일
# ---------------------------------------------------------------
cat > .gitignore <<'EOF'
__pycache__/
*.pyc
.venv/
.env
*.log
.DS_Store
EOF

cat > README.md <<'EOF'
# 맞춤 영양성분 체크기

편의점 가공식품의 바코드로 영양성분을 조회하고(없으면 영양성분표 OCR로 등록),
하루 목표 대비 앞으로 섭취해야 할 영양소를 보여주는 클라우드 네이티브 웹 서비스.

## 서비스
| 서비스 | 역할 | 로컬 포트 |
|---|---|---|
| gateway | 웹 화면, 서비스 연결 | 8000 |
| food_service | 바코드 조회, OCR, 식품 DB | 8001 |
| nutrition_service | 사용자 목표, 식단 기록, 영양 계산 | 8002 |

## 로컬 실행
    sudo docker compose up --build

확인: http://localhost:8000/health/all
EOF

# git 저장소 초기화 (이미 있으면 건너뜀)
if [ ! -d .git ]; then
  git init -b main
fi

echo "완료. 다음 명령으로 실행하세요: sudo docker compose up --build"
