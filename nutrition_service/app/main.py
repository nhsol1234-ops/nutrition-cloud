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
