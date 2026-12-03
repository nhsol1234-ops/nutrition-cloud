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
