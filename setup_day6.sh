#!/usr/bin/env bash
# 6일차: 비동기 OCR 파이프라인
#   사진 업로드 -> Blob Storage 저장 + Queue 등록 -> ocr_worker 가 Vision 으로 읽기 -> DB 저장 -> 임시 사진 삭제
# 사용법: cd ~/nutrition-cloud && bash setup_day6.sh && sudo docker compose up -d --build
set -e

mkdir -p ocr_worker

# ===============================================================
# food_service : 저장소 도우미
# ===============================================================
cat > food_service/app/storage.py <<'EOF'
"""사진은 Blob Storage 에, 분석 작업은 Queue Storage 에 넣는다 (로컬은 Azurite 에뮬레이터)."""
import json
import os

from azure.core.exceptions import ResourceExistsError
from azure.storage.blob import BlobServiceClient, ContentSettings
from azure.storage.queue import QueueClient

CONN = os.environ.get("AZURE_STORAGE_CONNECTION_STRING", "")
CONTAINER = os.environ.get("BLOB_CONTAINER", "label-photos")
QUEUE = os.environ.get("QUEUE_NAME", "ocr-jobs")


class StorageNotConfigured(Exception):
    pass


def _require():
    if not CONN:
        raise StorageNotConfigured("AZURE_STORAGE_CONNECTION_STRING 이 설정되지 않았습니다")


def upload_photo(blob_name: str, data: bytes, content_type: str) -> None:
    _require()
    container = BlobServiceClient.from_connection_string(CONN).get_container_client(CONTAINER)
    try:
        container.create_container()
    except ResourceExistsError:
        pass
    container.upload_blob(blob_name, data, overwrite=True,
                          content_settings=ContentSettings(content_type=content_type))


def delete_photo(blob_name: str) -> None:
    try:
        BlobServiceClient.from_connection_string(CONN).get_container_client(CONTAINER).delete_blob(blob_name)
    except Exception:
        pass


def enqueue(job_id: str, blob_name: str) -> None:
    _require()
    q = QueueClient.from_connection_string(CONN, QUEUE)
    try:
        q.create_queue()
    except ResourceExistsError:
        pass
    q.send_message(json.dumps({"job_id": job_id, "blob": blob_name}))
EOF

# ===============================================================
# food_service : 최종 main.py (식품 등록/조회 + 바코드 조회 + OCR 작업 접수)
# ===============================================================
cat > food_service/app/main.py <<'EOF'
import os
import uuid
from contextlib import contextmanager, asynccontextmanager
from typing import Optional

import psycopg2
from psycopg2.extras import RealDictCursor
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from . import off, storage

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
CREATE TABLE IF NOT EXISTS ocr_jobs (
    id          TEXT PRIMARY KEY,
    barcode     TEXT NOT NULL,
    blob_name   TEXT,
    status      TEXT NOT NULL DEFAULT 'queued',   -- queued | processing | done | failed
    draft       JSONB,
    missing     JSONB,
    raw_lines   JSONB,
    error       TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
"""

IMAGE_TYPES = {"image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/bmp": "bmp"}
MAX_IMAGE_BYTES = 10 * 1024 * 1024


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


# ---------------- 식품 등록/조회 ----------------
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
@app.get("/lookup/{barcode}")
def lookup(barcode: str):
    if not barcode.isdigit() or not (6 <= len(barcode) <= 20):
        raise HTTPException(status_code=422, detail="바코드는 숫자 6~20자리여야 합니다")

    with db() as cur:
        cur.execute("SELECT * FROM foods WHERE barcode = %s", (barcode,))
        row = cur.fetchone()
    if row:
        return {"found": True, "from": "db", "food": row}

    try:
        result = off.fetch_from_off(barcode)
    except off.OffError as e:
        return JSONResponse(status_code=502, content={
            "found": False, "need_ocr": False,
            "message": f"외부 API 조회에 실패했습니다. 잠시 후 다시 시도하세요. ({e})"})

    if result is None:
        return JSONResponse(status_code=404, content={
            "found": False, "need_ocr": True,
            "message": "외부 API에 정보가 없습니다. 영양성분표를 촬영해 등록해 주세요."})

    food, basis = result
    saved = upsert_food(FoodIn(**food))
    return {"found": True, "from": "api", "basis": basis, "food": saved}


# ---------------- OCR 작업: 접수만 하고, 실제 분석은 ocr_worker 가 비동기로 처리 ----------------
@app.post("/ocr/jobs", status_code=202)
def create_ocr_job(
    barcode: str = Form(..., description="등록할 제품의 바코드 번호(숫자)"),
    image: UploadFile = File(..., description="영양성분표 사진 (jpg/png/webp)"),
):
    """사진을 저장하고 분석 작업을 대기열에 넣는다. 결과는 GET /ocr/jobs/{job_id} 로 확인한다."""
    if not barcode.isdigit() or not (6 <= len(barcode) <= 20):
        raise HTTPException(status_code=422, detail="바코드는 숫자 6~20자리여야 합니다")
    ext = IMAGE_TYPES.get((image.content_type or "").lower())
    if not ext:
        raise HTTPException(status_code=415, detail="JPG, PNG, WEBP 사진만 올릴 수 있습니다")
    data = image.file.read(MAX_IMAGE_BYTES + 1)
    if len(data) > MAX_IMAGE_BYTES:
        raise HTTPException(status_code=413, detail="이미지는 10MB 이하여야 합니다")

    job_id = uuid.uuid4().hex
    blob_name = f"{job_id}.{ext}"
    try:
        storage.upload_photo(blob_name, data, image.content_type)
        with db() as cur:
            cur.execute("INSERT INTO ocr_jobs (id, barcode, blob_name) VALUES (%s, %s, %s)",
                        (job_id, barcode, blob_name))
        storage.enqueue(job_id, blob_name)
    except storage.StorageNotConfigured as e:
        raise HTTPException(status_code=503, detail=str(e))
    except Exception as e:
        storage.delete_photo(blob_name)
        with db() as cur:
            cur.execute("UPDATE ocr_jobs SET status='failed', error=%s, updated_at=now() WHERE id=%s",
                        (f"접수 실패: {e}"[:300], job_id))
        raise HTTPException(status_code=502, detail=f"사진을 저장소에 올리지 못했습니다: {e}")
    return {"job_id": job_id, "status": "queued"}


@app.get("/ocr/jobs/{job_id}")
def get_ocr_job(job_id: str):
    with db() as cur:
        cur.execute("""SELECT id, barcode, status, draft, missing, raw_lines, error, created_at, updated_at
                       FROM ocr_jobs WHERE id = %s""", (job_id,))
        row = cur.fetchone()
    if not row:
        raise HTTPException(status_code=404, detail="작업을 찾을 수 없습니다")
    return row
EOF

rm -f food_service/app/ocr.py
cat > food_service/requirements.txt <<'EOF'
fastapi==0.115.*
uvicorn[standard]==0.30.*
psycopg2-binary==2.9.*
httpx==0.27.*
python-multipart==0.0.*
azure-storage-blob==12.*
azure-storage-queue==12.*
EOF

# ===============================================================
# ocr_worker : 대기열을 처리하는 별도 서비스 (큐가 쌓이면 Container Apps 가 개수를 늘린다)
# ===============================================================
cat > ocr_worker/ocr.py <<'EOF'
"""영양성분표 사진 -> (Azure AI Vision Read) 글자 -> 영양소 값 추출."""
import os
import re

import httpx

API_VERSION = "2024-02-01"


class OcrError(Exception):
    pass


class OcrNotConfigured(OcrError):
    pass


def azure_read_lines(image_bytes: bytes) -> list:
    """Azure AI Vision Image Analysis 4.0 Read 로 사진 속 글자를 줄 단위로 읽는다."""
    endpoint = os.environ.get("AZURE_VISION_ENDPOINT", "").strip()
    key = os.environ.get("AZURE_VISION_KEY", "").strip()
    if not endpoint or not key:
        raise OcrNotConfigured("OCR 서비스(AZURE_VISION_ENDPOINT / AZURE_VISION_KEY)가 설정되지 않았습니다")
    try:
        r = httpx.post(
            f"{endpoint.rstrip('/')}/computervision/imageanalysis:analyze",
            params={"features": "read", "api-version": API_VERSION},
            headers={"Ocp-Apim-Subscription-Key": key, "Content-Type": "application/octet-stream"},
            content=image_bytes,
            timeout=30.0,
        )
    except httpx.HTTPError as e:
        raise OcrError(f"Azure 호출 실패: {e}")
    if r.status_code != 200:
        raise OcrError(f"Azure 응답 오류 HTTP {r.status_code}: {r.text[:200]}")
    blocks = (r.json().get("readResult") or {}).get("blocks") or []
    return [ln["text"] for b in blocks for ln in b.get("lines", [])]


_NUM = r"(\d+(?:\.\d+)?)"
_NUMT = r"(\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?)"  # 1,500 처럼 천 단위 쉼표 허용
_FIELDS = {
    "carbs_g": r"탄수화물",
    "sugar_g": r"당류",
    "protein_g": r"단백질",
    "fat_g": r"(?<!트랜스)(?<!포화)지방",
    "sodium_mg": r"나트륨",
}


def _to_unit(value: float, unit: str, want: str) -> float:
    unit = unit.replace("㎎", "mg")
    if want == "mg":
        return value * 1000 if unit == "g" else value
    return value / 1000 if unit == "mg" else value


def parse_label(lines: list) -> dict:
    """글자 줄 목록 -> 영양소 dict. 못 읽은 항목은 None 으로 두고 missing 에 모은다."""
    flat = re.sub(r"\s+", "", "\n".join(lines)).lower()
    out = {k: None for k in ("calories", *_FIELDS)}

    # 칼로리: 표 아래 '2,000kcal 기준' 문구는 제외
    m = re.search(rf"(?<![\d,]){_NUM}kcal(?!기준)", flat) or re.search(rf"열량[:：]?{_NUM}", flat)
    if m:
        out["calories"] = float(m.group(1))

    for field, name in _FIELDS.items():
        m = re.search(rf"{name}[:：]?{_NUMT}(mg|㎎|g)", flat)
        if m:
            value = float(m.group(1).replace(",", ""))
            out[field] = round(_to_unit(value, m.group(2), "mg" if field == "sodium_mg" else "g"), 2)

    serving = None
    m = re.search(rf"(총내용량|1회제공량|내용량)[:：]?{_NUM}(ml|㎖|g|l)", flat)
    if m:
        label = {"총내용량": "총 내용량", "1회제공량": "1회 제공량", "내용량": "내용량"}[m.group(1)]
        serving = f"{label} {m.group(2)}{m.group(3).replace('㎖', 'ml')}"

    missing = [k for k, v in out.items() if v is None]
    return {"values": out, "serving_desc": serving, "missing": missing}
EOF

cat > ocr_worker/worker.py <<'EOF'
"""대기열(Queue Storage)에서 OCR 작업을 하나씩 꺼내 처리한다.

흐름: 큐 메시지 -> Blob 에서 사진 내려받기 -> Vision 으로 글자 읽기 -> 영양소 추출
      -> DB(ocr_jobs)에 결과 저장 -> 임시 사진 삭제 -> 메시지 삭제
실패하면 MAX_ATTEMPTS 번까지 다시 시도하고, 그래도 안 되면 failed 로 기록한다.
"""
import json
import os
import time

import psycopg2
from psycopg2.extras import Json
from azure.core.exceptions import ResourceExistsError
from azure.storage.blob import BlobServiceClient
from azure.storage.queue import QueueClient

import ocr

DATABASE_URL = os.environ["DATABASE_URL"]
CONN = os.environ["AZURE_STORAGE_CONNECTION_STRING"]
CONTAINER = os.environ.get("BLOB_CONTAINER", "label-photos")
QUEUE = os.environ.get("QUEUE_NAME", "ocr-jobs")
VISIBILITY = int(os.environ.get("VISIBILITY_TIMEOUT", "120"))  # 처리 중 메시지가 다시 보이기까지(초)
MAX_ATTEMPTS = int(os.environ.get("MAX_ATTEMPTS", "3"))
POLL = float(os.environ.get("POLL_SECONDS", "2"))


def log(*a):
    print(*a, flush=True)


def db_exec(sql, params=()):
    conn = psycopg2.connect(DATABASE_URL)
    try:
        with conn:
            with conn.cursor() as cur:
                cur.execute(sql, params)
                return cur.fetchone() if cur.description else None
    finally:
        conn.close()


def wait_ready():
    """DB 와 ocr_jobs 표(food_service 가 만든다)가 준비될 때까지 기다린다."""
    while True:
        try:
            db_exec("SELECT 1 FROM ocr_jobs LIMIT 1")
            return
        except Exception as e:
            log("DB 준비 대기 중:", str(e).strip().splitlines()[0])
            time.sleep(3)


def finish(queue, blobs, msg, blob_name):
    """임시 사진과 큐 메시지를 지운다 (저장 공간·비용 절약)."""
    try:
        blobs.delete_blob(blob_name)
    except Exception:
        pass
    queue.delete_message(msg)


def handle(queue, blobs, msg):
    try:
        payload = json.loads(msg.content)
        job_id, blob_name = payload["job_id"], payload["blob"]
    except Exception:
        log("형식이 잘못된 메시지를 버립니다:", msg.content[:100])
        queue.delete_message(msg)
        return

    row = db_exec("SELECT status, barcode FROM ocr_jobs WHERE id = %s", (job_id,))
    if not row or row[0] in ("done", "failed"):   # 이미 처리됐거나 없는 작업(중복 전달)
        finish(queue, blobs, msg, blob_name)
        return
    barcode = row[1]

    db_exec("UPDATE ocr_jobs SET status='processing', updated_at=now() WHERE id=%s", (job_id,))
    try:
        data = blobs.download_blob(blob_name).readall()
        lines = ocr.azure_read_lines(data)
        parsed = ocr.parse_label(lines)
        draft = {"barcode": barcode, "name": "", "serving_desc": parsed["serving_desc"],
                 **parsed["values"], "source": "ocr"}
        db_exec("""UPDATE ocr_jobs SET status='done', draft=%s, missing=%s, raw_lines=%s,
                   error=NULL, updated_at=now() WHERE id=%s""",
                (Json(draft), Json(parsed["missing"]), Json(lines), job_id))
        log(f"완료 {job_id} (못 읽은 항목: {parsed['missing'] or '없음'})")
        finish(queue, blobs, msg, blob_name)
    except Exception as e:
        reason = str(e)[:300]
        final = isinstance(e, ocr.OcrNotConfigured) or msg.dequeue_count >= MAX_ATTEMPTS
        if final:
            db_exec("UPDATE ocr_jobs SET status='failed', error=%s, updated_at=now() WHERE id=%s", (reason, job_id))
            log(f"실패 {job_id}: {reason}")
            finish(queue, blobs, msg, blob_name)
        else:  # 메시지는 지우지 않는다 -> VISIBILITY 초 뒤에 다시 전달돼 재시도
            db_exec("UPDATE ocr_jobs SET status='queued', error=%s, updated_at=now() WHERE id=%s", (reason, job_id))
            log(f"재시도 예정 {job_id} ({msg.dequeue_count}/{MAX_ATTEMPTS}): {reason}")


def main():
    log("ocr_worker 시작")
    wait_ready()
    queue = QueueClient.from_connection_string(CONN, QUEUE)
    blobs = BlobServiceClient.from_connection_string(CONN).get_container_client(CONTAINER)
    while True:   # 저장소가 아직 안 떴을 수 있으니 큐가 만들어질 때까지 재시도
        try:
            queue.create_queue()
            break
        except ResourceExistsError:
            break
        except Exception as e:
            log("저장소 준비 대기 중:", str(e).strip().splitlines()[0][:200])
            time.sleep(3)
    while True:
        try:
            got = False
            for msg in queue.receive_messages(messages_per_page=5, visibility_timeout=VISIBILITY):
                got = True
                handle(queue, blobs, msg)
            if not got:
                time.sleep(POLL)
        except Exception as e:   # 큐가 아직 없거나 저장소 일시 오류 등: 잠시 뒤 다시 시도
            log("대기열 읽기 오류:", str(e).strip().splitlines()[0][:200])
            time.sleep(5)


if __name__ == "__main__":
    main()
EOF

cat > ocr_worker/requirements.txt <<'EOF'
httpx==0.27.*
psycopg2-binary==2.9.*
azure-storage-blob==12.*
azure-storage-queue==12.*
EOF

cat > ocr_worker/Dockerfile <<'EOF'
FROM python:3.10-slim
WORKDIR /code
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY ocr.py worker.py ./
CMD ["python", "-u", "worker.py"]
EOF

# ===============================================================
# docker-compose.yml (최종본): Azurite(로컬 Azure Storage 에뮬레이터) + ocr_worker 추가
# ===============================================================
cat > docker-compose.yml <<'EOF'
# 로컬 개발용. 비밀번호/키는 개발용 값이며 Azure에서는 Key Vault로 관리한다.
# azurite = Azure Blob/Queue Storage 에뮬레이터 (연결 문자열은 Microsoft 가 공개한 개발용 고정값)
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

  azurite:
    image: mcr.microsoft.com/azure-storage/azurite
    command: azurite --blobHost 0.0.0.0 --queueHost 0.0.0.0 --tableHost 0.0.0.0 --skipApiVersionCheck --loose
    volumes:
      - azuritedata:/data

  food_service:
    build: ./food_service
    environment:
      DATABASE_URL: postgresql://nutrition:nutrition_pw@db:5432/nutrition
      AZURE_STORAGE_CONNECTION_STRING: "DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw==;BlobEndpoint=http://azurite:10000/devstoreaccount1;QueueEndpoint=http://azurite:10001/devstoreaccount1;"
    ports:
      - "8001:8000"
    depends_on:
      db:
        condition: service_healthy
      azurite:
        condition: service_started

  nutrition_service:
    build: ./nutrition_service
    environment:
      DATABASE_URL: postgresql://nutrition:nutrition_pw@db:5432/nutrition
    ports:
      - "8002:8000"
    depends_on:
      db:
        condition: service_healthy

  ocr_worker:
    build: ./ocr_worker
    restart: unless-stopped
    environment:
      DATABASE_URL: postgresql://nutrition:nutrition_pw@db:5432/nutrition
      AZURE_STORAGE_CONNECTION_STRING: "DefaultEndpointsProtocol=http;AccountName=devstoreaccount1;AccountKey=Eby8vdM02xNOcqFlqUwJPLlmEtlCDXJ1OUzFT50uSRZ6IFsuFq2UVErCz4I6tq/K1SZFPTOtr/KBHBeksoGMGw==;BlobEndpoint=http://azurite:10000/devstoreaccount1;QueueEndpoint=http://azurite:10001/devstoreaccount1;"
      AZURE_VISION_ENDPOINT: ${AZURE_VISION_ENDPOINT:-}
      AZURE_VISION_KEY: ${AZURE_VISION_KEY:-}
    depends_on:
      db:
        condition: service_healthy
      azurite:
        condition: service_started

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
  azuritedata:
EOF

cat > .env.example <<'EOF'
# 이 파일을 .env 로 복사해서 값을 채우세요 (.env 는 git 에 올라가지 않습니다)
# Vision 엔드포인트는 Cloud Shell 에서 확인한 값입니다.
AZURE_VISION_ENDPOINT=https://koreacentral.api.cognitive.microsoft.com/
# 키: az cognitiveservices account keys list -n nutrition-vision-<SFX> -g nutrition-rg --query key1 -o tsv
AZURE_VISION_KEY=
EOF

# ===============================================================
# 웹 화면: "사진에서 읽기"를 '접수 -> 결과 확인(2초마다)' 방식으로 교체
# ===============================================================
python3 - <<'PY'
p = "gateway/static/index.html"
s = open(p, encoding="utf-8").read()
NEW = r'''function applyDraft(data) {
  const d = data.draft, set = (id, v) => { if (v !== null && v !== undefined) $(id).value = v; };
  set("rServing", d.serving_desc); set("rCal", d.calories); set("rCarb", d.carbs_g);
  set("rProt", d.protein_g); set("rFat", d.fat_g); set("rSugar", d.sugar_g); set("rNa", d.sodium_mg);
  ocrUsed = true;
  const miss = (data.missing || []).map((k) => LABELS[k][0]);
  show("ocrMsg", miss.length ? `못 읽은 항목: ${miss.join(", ")} — 직접 입력해 주세요. 읽은 값도 꼭 확인하세요.`
                             : "다 읽었어요. 포장지와 같은지 확인해 주세요.", miss.length > 0);
}

async function runOcr() {
  const file = $("photo").files[0];
  if (!file) return show("ocrMsg", "사진을 먼저 선택해 주세요.", true);
  $("runOcr").disabled = true;
  show("ocrMsg", "사진을 올리는 중입니다…");
  const fd = new FormData(); fd.append("barcode", currentBarcode); fd.append("image", file);
  const r = await api(`${FOOD}/ocr/jobs`, { method: "POST", body: fd });
  if (!r.ok) { $("runOcr").disabled = false; return show("ocrMsg", detailOf(r), true); }

  const jobId = r.data.job_id, started = Date.now();
  while (Date.now() - started < 90000) {
    await new Promise((res) => setTimeout(res, 2000));
    const s = await api(`${FOOD}/ocr/jobs/${jobId}`);
    if (!s.ok) continue;
    if (s.data.status === "done") { $("runOcr").disabled = false; return applyDraft(s.data); }
    if (s.data.status === "failed") {
      $("runOcr").disabled = false;
      return show("ocrMsg", `사진을 읽지 못했어요. 아래에 직접 입력해 주세요.${s.data.error ? " (" + s.data.error + ")" : ""}`, true);
    }
    show("ocrMsg", s.data.status === "processing" ? "사진을 분석하고 있어요…" : "접수됐어요. 차례를 기다리는 중이에요…");
  }
  $("runOcr").disabled = false;
  show("ocrMsg", "시간이 오래 걸리고 있어요. 잠시 후 다시 시도하거나 직접 입력해 주세요.", true);
}

'''
if "ocr/jobs" in s:
    print("화면은 이미 적용돼 있습니다")
else:
    a = s.index("async function runOcr() {")
    b = s.index("async function saveFood() {")
    s = s[:a] + NEW + s[b:]
    open(p, "w", encoding="utf-8").write(s)
    print("화면 수정 완료")
PY

echo "완료. 다음 명령으로 다시 빌드하세요: sudo docker compose up -d --build"
echo "azurite 이미지(mcr.microsoft.com)를 처음 받으니 몇 분 걸릴 수 있어요."
