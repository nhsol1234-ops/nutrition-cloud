"""Open Food Facts 조회. 영양성분은 가능하면 '1회 제공량' 기준으로 변환한다."""
import httpx

OFF_URL = "https://world.openfoodfacts.org/api/v2/product/{barcode}.json"
FIELDS = "code,product_name,product_name_ko,brands,serving_size,serving_quantity,nutriments"
HEADERS = {"User-Agent": "NutritionChecker/1.0 (university student project)"}


class OffError(Exception):
    """네트워크 오류 등 조회 자체가 실패한 경우 (제품이 없는 것과 구분한다)."""


def _num(nutriments: dict, key: str):
    v = nutriments.get(key)
    try:
        return float(v) if v is not None and v != "" else None
    except (TypeError, ValueError):
        return None


def parse_product(barcode: str, product: dict):
    """OFF 제품 JSON -> foods 테이블 형식 dict. 칼로리를 알 수 없으면 None."""
    n = product.get("nutriments") or {}
    name = (product.get("product_name_ko") or product.get("product_name") or "").strip()
    if not name:
        return None

    serving_g = None
    try:
        serving_g = float(product.get("serving_quantity")) if product.get("serving_quantity") else None
    except (TypeError, ValueError):
        pass

    def pick(base: str):
        """(값, 기준) 반환. 1회 제공량 > 100g 값을 제공량 g으로 환산 > 100g 값 순."""
        v = _num(n, f"{base}_serving")
        if v is not None:
            return v, "serving"
        v = _num(n, f"{base}_100g")
        if v is not None:
            if serving_g:
                return v * serving_g / 100, "serving"
            return v, "100g"
        return None, None

    kcal, basis = pick("energy-kcal")
    if kcal is None:
        return None

    def val(base: str):
        v, b = pick(base)
        return 0.0 if v is None else v

    sodium_g, _ = pick("sodium")
    if sodium_g is None:  # 소금(salt)만 있는 경우 나트륨 = 소금 / 2.5
        salt_g, _ = pick("salt")
        sodium_g = salt_g / 2.5 if salt_g is not None else 0.0

    if basis == "serving":
        desc = product.get("serving_size") or (f"1회 제공량 {serving_g:g}g" if serving_g else "1회 제공량")
    else:
        desc = "100g 기준 (1회 제공량 정보 없음)"

    return {
        "barcode": barcode,
        "name": name[:200],
        "brand": (product.get("brands") or "").split(",")[0].strip() or None,
        "serving_desc": desc,
        "calories": round(kcal, 1),
        "carbs_g": round(val("carbohydrates"), 1),
        "protein_g": round(val("proteins"), 1),
        "fat_g": round(val("fat"), 1),
        "sugar_g": round(val("sugars"), 1),
        "sodium_mg": round(sodium_g * 1000, 1),
        "source": "api",
    }, basis


def fetch_from_off(barcode: str):
    """성공 시 (food dict, basis), 제품이 없거나 영양정보가 부족하면 None. 통신 실패는 OffError."""
    try:
        r = httpx.get(OFF_URL.format(barcode=barcode), params={"fields": FIELDS},
                      headers=HEADERS, timeout=6.0)
    except httpx.HTTPError as e:
        raise OffError(str(e))
    if r.status_code == 404:
        return None
    if r.status_code != 200:
        raise OffError(f"HTTP {r.status_code}")
    data = r.json()
    if data.get("status") != 1 or not data.get("product"):
        return None
    return parse_product(barcode, data["product"])
