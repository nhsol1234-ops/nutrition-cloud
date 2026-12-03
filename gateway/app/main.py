import json
import os

import httpx
from fastapi import FastAPI, Request, Response
from fastapi.staticfiles import StaticFiles

FOOD_URL = os.environ.get("FOOD_SERVICE_URL", "http://food_service:8000")
NUTRITION_URL = os.environ.get("NUTRITION_SERVICE_URL", "http://nutrition_service:8000")

app = FastAPI(title="Gateway")
METHODS = ["GET", "POST", "PUT", "DELETE"]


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


async def _proxy(base: str, path: str, request: Request) -> Response:
    """요청(파일 업로드 포함)을 그대로 해당 서비스로 전달하고 응답을 돌려준다."""
    headers = {k: v for k, v in request.headers.items() if k.lower() in ("content-type", "accept")}
    body = await request.body()
    try:
        async with httpx.AsyncClient(timeout=40.0) as client:
            r = await client.request(request.method, f"{base}/{path}",
                                     params=dict(request.query_params), content=body, headers=headers)
    except httpx.HTTPError as e:
        return Response(content=json.dumps({"detail": f"서비스에 연결하지 못했습니다: {e}"}),
                        status_code=502, media_type="application/json")
    return Response(content=r.content, status_code=r.status_code,
                    media_type=r.headers.get("content-type"))


@app.api_route("/api/food/{path:path}", methods=METHODS)
async def food_proxy(path: str, request: Request):
    return await _proxy(FOOD_URL, path, request)


@app.api_route("/api/nutrition/{path:path}", methods=METHODS)
async def nutrition_proxy(path: str, request: Request):
    return await _proxy(NUTRITION_URL, path, request)


# 반드시 API 라우트 뒤에 마운트
app.mount("/", StaticFiles(directory="static", html=True), name="static")
