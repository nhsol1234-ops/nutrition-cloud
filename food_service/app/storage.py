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
