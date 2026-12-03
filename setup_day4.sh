#!/usr/bin/env bash
# 4일차: 영양성분표 OCR (Azure AI Vision Read) + 글자에서 영양소 추출
# 사용법: cd ~/nutrition-cloud && bash setup_day4.sh && sudo docker compose up -d --build
set -e

# ---------------------------------------------------------------
# OCR 호출 + 영양성분 파서
# ---------------------------------------------------------------
cat > food_service/app/ocr.py <<'EOF'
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
        raise OcrNotConfigured("AZURE_VISION_ENDPOINT / AZURE_VISION_KEY 가 설정되지 않았습니다")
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


# ---------------- 파서 ----------------
_NUM = r"(\d+(?:\.\d+)?)"
_NUMT = r"(\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?)"  # 1,500 처럼 천 단위 쉼표 허용
# 이름 -> (필드, 허용 단위). 트랜스지방/포화지방이 '지방'으로 잘못 잡히지 않게 한다.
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

# ---------------------------------------------------------------
# main.py 에 POST /ocr 추가 (이미 있으면 건너뜀)
# ---------------------------------------------------------------
if ! grep -q '"/ocr"' food_service/app/main.py; then
cat >> food_service/app/main.py <<'EOF'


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
EOF
fi

# 업로드 처리에 필요한 패키지
grep -q "python-multipart" food_service/requirements.txt || echo "python-multipart==0.0.*" >> food_service/requirements.txt

# ---------------------------------------------------------------
# docker-compose.yml : food_service 에 Azure 키를 .env 에서 전달
# ---------------------------------------------------------------
if ! grep -q AZURE_VISION docker-compose.yml; then
python3 - <<'PY'
import re
p = "docker-compose.yml"
s = open(p, encoding="utf-8").read()
pat = re.compile(r"(  food_service:\n    build: \./food_service\n    environment:\n      DATABASE_URL: [^\n]+\n)")
add = ("      AZURE_VISION_ENDPOINT: ${AZURE_VISION_ENDPOINT:-}\n"
       "      AZURE_VISION_KEY: ${AZURE_VISION_KEY:-}\n")
new, n = pat.subn(lambda m: m.group(1) + add, s, count=1)
assert n == 1, "docker-compose.yml 형식이 달라 자동 수정에 실패했습니다"
open(p, "w", encoding="utf-8").write(new)
PY
fi

[ -f .env.example ] || cat > .env.example <<'EOF'
# 이 파일을 .env 로 복사해서 값을 채우세요 (.env 는 git 에 올라가지 않습니다)
AZURE_VISION_ENDPOINT=https://<리소스이름>.cognitiveservices.azure.com/
AZURE_VISION_KEY=
EOF

echo "완료. 다음 명령으로 다시 빌드하세요: sudo docker compose up -d --build"
echo "Azure 키를 넣기 전에도 빌드는 되며, /ocr 는 503(미설정)을 돌려줍니다."
