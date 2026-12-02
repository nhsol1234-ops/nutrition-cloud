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
