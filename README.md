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
