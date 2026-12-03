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
