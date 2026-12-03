#!/usr/bin/env bash
# 5일차: gateway 웹 화면 (사용자 설정, 바코드 조회, 등록/OCR, 오늘 남은 영양소)
# 사용법: cd ~/nutrition-cloud && bash setup_day5.sh && sudo docker compose up -d --build
# 접속: http://localhost:8000
set -e

# ---------------------------------------------------------------
# gateway: 브라우저 요청을 각 서비스로 전달하는 프록시 + 정적 화면
# ---------------------------------------------------------------
cat > gateway/app/main.py <<'EOF'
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
EOF

# ---------------------------------------------------------------
# 화면 (HTML + CSS + JS 한 파일)
# ---------------------------------------------------------------
cat > gateway/static/index.html <<'EOF'
<!doctype html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>맞춤 영양성분 체크기</title>
<style>
  :root {
    --bg:#f4f6f3; --card:#ffffff; --ink:#1d2a24; --muted:#66756d; --line:#dfe5e0;
    --accent:#2f7d5b; --accent-ink:#ffffff; --track:#e6ebe7;
    --warn:#c98a12; --over:#c2402f; --soft:#eef5f1;
  }
  @media (prefers-color-scheme: dark) {
    :root { --bg:#141a17; --card:#1d2622; --ink:#e7eee9; --muted:#97a69d; --line:#2d3a34;
            --accent:#4cae85; --accent-ink:#0f1a14; --track:#2a352f; --soft:#22302a; }
  }
  * { box-sizing:border-box; }
  body { margin:0; background:var(--bg); color:var(--ink);
         font:15px/1.5 -apple-system,"Noto Sans KR","Malgun Gothic",system-ui,sans-serif; }
  .wrap { max-width:720px; margin:0 auto; padding:20px 16px 60px; }
  h1 { font-size:22px; margin:6px 0 2px; }
  .sub { color:var(--muted); margin:0 0 18px; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:14px;
          padding:16px; margin-bottom:14px; }
  .card h2 { font-size:16px; margin:0 0 12px; display:flex; align-items:center; gap:8px; }
  .step { background:var(--accent); color:var(--accent-ink); width:22px; height:22px; border-radius:50%;
          font-size:12px; display:inline-flex; align-items:center; justify-content:center; }
  label { display:block; font-size:12px; color:var(--muted); margin:0 0 3px; }
  input, select { width:100%; padding:9px 10px; border:1px solid var(--line); border-radius:9px;
                  background:var(--bg); color:var(--ink); font:inherit; }
  input:focus, select:focus { outline:2px solid var(--accent); outline-offset:-1px; }
  .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(130px,1fr)); gap:10px; }
  .row { display:flex; gap:8px; align-items:flex-end; }
  .row > .grow { flex:1; }
  button { padding:9px 14px; border:0; border-radius:9px; background:var(--accent); color:var(--accent-ink);
           font:inherit; font-weight:600; cursor:pointer; white-space:nowrap; }
  button.ghost { background:transparent; color:var(--accent); border:1px solid var(--line); }
  button.small { padding:4px 9px; font-size:12px; }
  button:disabled { opacity:.5; cursor:default; }
  .msg { margin-top:10px; padding:9px 11px; border-radius:9px; background:var(--soft); font-size:14px; }
  .msg.err { background:rgba(194,64,47,.12); color:var(--over); }
  .hidden { display:none; }
  .food-name { font-size:17px; font-weight:700; }
  .meta { color:var(--muted); font-size:13px; }
  .chips { display:flex; flex-wrap:wrap; gap:6px; margin:8px 0 12px; }
  .chip { background:var(--soft); border-radius:99px; padding:3px 10px; font-size:13px; }
  .nutri { margin:12px 0; }
  .nutri .top { display:flex; justify-content:space-between; gap:8px; font-size:14px; }
  .nutri .top b { font-weight:600; }
  .nutri .rem { font-size:12px; color:var(--muted); }
  .track { height:9px; border-radius:99px; background:var(--track); overflow:hidden; margin:5px 0 3px; }
  .fill { height:100%; background:var(--accent); border-radius:99px; transition:width .4s; }
  .fill.warn { background:var(--warn); } .fill.over { background:var(--over); }
  .rem.over { color:var(--over); font-weight:600; }
  .tag { font-size:11px; padding:1px 7px; border-radius:99px; border:1px solid var(--line); color:var(--muted); margin-left:6px; }
  .meal { display:flex; justify-content:space-between; align-items:center; gap:8px;
          padding:8px 0; border-top:1px solid var(--line); font-size:14px; }
  .meal:first-child { border-top:0; }
  .empty { color:var(--muted); font-size:14px; }
  .hint { font-size:12px; color:var(--muted); margin-top:4px; }
</style>
</head>
<body>
<div class="wrap">
  <h1>맞춤 영양성분 체크기</h1>
  <p class="sub">바코드로 식품을 찾고, 오늘 앞으로 더 먹어도 되는 영양소를 확인하세요.</p>

  <!-- 1. 사용자 -->
  <section class="card" id="userCard">
    <h2><span class="step">1</span>내 정보와 목표</h2>
    <div class="grid">
      <div><label for="uName">이름</label><input id="uName" placeholder="이름"></div>
      <div><label for="uSex">성별</label>
        <select id="uSex"><option value="male">남성</option><option value="female">여성</option></select></div>
      <div><label for="uAge">나이</label><input id="uAge" type="number" min="10" max="100" placeholder="25"></div>
      <div><label for="uHeight">키 (cm)</label><input id="uHeight" type="number" placeholder="175"></div>
      <div><label for="uWeight">몸무게 (kg)</label><input id="uWeight" type="number" placeholder="70"></div>
      <div><label for="uActivity">활동량</label>
        <select id="uActivity">
          <option value="sedentary">거의 안 움직임</option><option value="light" selected>가벼운 활동</option>
          <option value="moderate">보통 활동</option><option value="active">매우 활동적</option></select></div>
      <div><label for="uGoal">목표</label>
        <select id="uGoal">
          <option value="diet">다이어트</option><option value="maintain" selected>유지</option>
          <option value="bulk">벌크업</option></select></div>
    </div>
    <div class="row" style="margin-top:12px">
      <button id="saveUser">저장</button>
      <button class="ghost" id="newUser">새 사용자로 시작</button>
    </div>
    <div id="userMsg" class="msg hidden"></div>
  </section>

  <!-- 2. 식품 조회 -->
  <section class="card">
    <h2><span class="step">2</span>바코드로 식품 찾기</h2>
    <div class="row">
      <div class="grow"><label for="barcode">바코드 번호 (숫자)</label>
        <input id="barcode" inputmode="numeric" placeholder="예: 8801073211520"></div>
      <button id="lookup">조회</button>
    </div>
    <div id="lookupMsg" class="msg hidden"></div>

    <!-- 조회 결과 -->
    <div id="foodBox" class="hidden" style="margin-top:14px">
      <div class="food-name" id="fName"></div>
      <div class="meta" id="fMeta"></div>
      <div class="chips" id="fChips"></div>
      <div class="row">
        <div style="width:130px"><label for="servings">먹은 개수</label>
          <input id="servings" type="number" min="0.1" step="0.5" value="1"></div>
        <button id="addMeal">오늘 먹은 것으로 기록</button>
      </div>
    </div>

    <!-- API에 없을 때: 사진(OCR) 또는 직접 입력 -->
    <div id="regBox" class="hidden" style="margin-top:14px">
      <div class="meta" style="margin-bottom:8px">영양성분표 사진을 올리면 글자를 읽어 채워 줍니다. 읽은 값은 꼭 확인하고 고쳐 주세요.</div>
      <div class="row">
        <div class="grow"><label for="photo">영양성분표 사진</label>
          <input id="photo" type="file" accept="image/*"></div>
        <button class="ghost" id="runOcr">사진에서 읽기</button>
      </div>
      <div id="ocrMsg" class="msg hidden"></div>
      <div class="grid" style="margin-top:12px">
        <div style="grid-column:1/-1"><label for="rName">제품명 *</label><input id="rName"></div>
        <div style="grid-column:1/-1"><label for="rServing">기준 (예: 1캔(355ml))</label><input id="rServing"></div>
        <div><label for="rCal">열량 kcal *</label><input id="rCal" type="number" step="any" min="0"></div>
        <div><label for="rCarb">탄수화물 g</label><input id="rCarb" type="number" step="any" min="0"></div>
        <div><label for="rProt">단백질 g</label><input id="rProt" type="number" step="any" min="0"></div>
        <div><label for="rFat">지방 g</label><input id="rFat" type="number" step="any" min="0"></div>
        <div><label for="rSugar">당류 g</label><input id="rSugar" type="number" step="any" min="0"></div>
        <div><label for="rNa">나트륨 mg</label><input id="rNa" type="number" step="any" min="0"></div>
      </div>
      <div class="hint">영양성분은 포장지에 적힌 기준(1회 제공량 또는 총 내용량) 그대로, 1개를 먹었을 때의 값으로 입력하세요.</div>
      <div class="row" style="margin-top:12px">
        <div style="width:130px"><label for="rServings">먹은 개수</label>
          <input id="rServings" type="number" min="0.1" step="0.5" value="1"></div>
        <button id="saveFood">저장하고 오늘 기록에 추가</button>
      </div>
    </div>
  </section>

  <!-- 3. 오늘 현황 -->
  <section class="card">
    <h2><span class="step">3</span>오늘의 영양 현황 <span class="meta" id="todayLabel"></span></h2>
    <div id="summary"><div class="empty">먼저 내 정보를 저장하세요.</div></div>
    <h2 style="margin-top:18px;font-size:14px">오늘 먹은 것</h2>
    <div id="meals"><div class="empty">아직 기록이 없습니다.</div></div>
  </section>
</div>

<script>
const FOOD = "/api/food", NUT = "/api/nutrition";
const $ = (id) => document.getElementById(id);
const LABELS = {
  calories:["열량","kcal"], carbs_g:["탄수화물","g"], protein_g:["단백질","g"],
  fat_g:["지방","g"], sugar_g:["당류","g"], sodium_mg:["나트륨","mg"]
};
let userId = null;
let ocrUsed = false;
let currentBarcode = "";

try { userId = localStorage.getItem("nc_user_id"); } catch (e) {}

function el(tag, props = {}, ...kids) {
  const n = document.createElement(tag);
  for (const [k, v] of Object.entries(props)) {
    if (k === "class") n.className = v; else if (k === "text") n.textContent = v; else n[k] = v;
  }
  kids.forEach((c) => n.append(c));
  return n;
}
function show(id, text, isErr = false) {
  const m = $(id); m.textContent = text; m.className = "msg" + (isErr ? " err" : "");
}
function hide(id) { $(id).className = "msg hidden"; }
const fmt = (n) => (Math.round(n * 10) / 10).toLocaleString("ko-KR");

async function api(url, opts) {
  try {
    const r = await fetch(url, opts);
    let data = null;
    try { data = await r.json(); } catch (e) {}
    return { ok: r.ok, status: r.status, data };
  } catch (e) {
    return { ok: false, status: 0, data: { detail: "서버에 연결할 수 없습니다." } };
  }
}
const detailOf = (r) => {
  const d = r.data && (r.data.detail || r.data.message);
  if (Array.isArray(d)) return "입력값을 확인해 주세요: " + d.map((x) => x.loc.slice(-1)[0]).join(", ");
  return d || "알 수 없는 오류가 발생했습니다.";
};
const jsonOpts = (method, body) => ({ method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });

/* ---------------- 사용자 ---------------- */
function fillUserForm(u) {
  $("uName").value = u.name; $("uSex").value = u.sex; $("uAge").value = u.age;
  $("uHeight").value = u.height_cm; $("uWeight").value = u.weight_kg;
  $("uActivity").value = u.activity_level; $("uGoal").value = u.goal;
}
async function saveUser() {
  const body = {
    name: $("uName").value.trim(), sex: $("uSex").value, age: +$("uAge").value,
    height_cm: +$("uHeight").value, weight_kg: +$("uWeight").value,
    activity_level: $("uActivity").value, goal: $("uGoal").value,
  };
  if (!body.name) return show("userMsg", "이름을 입력해 주세요.", true);
  const r = userId ? await api(`${NUT}/users/${userId}`, jsonOpts("PUT", body))
                   : await api(`${NUT}/users`, jsonOpts("POST", body));
  if (!r.ok) return show("userMsg", detailOf(r), true);
  userId = String(r.data.user.id);
  try { localStorage.setItem("nc_user_id", userId); } catch (e) {}
  show("userMsg", "저장했습니다. 하루 목표가 계산되었어요.");
  refresh();
}
function newUser() {
  userId = null;
  try { localStorage.removeItem("nc_user_id"); } catch (e) {}
  ["uName","uAge","uHeight","uWeight"].forEach((i) => ($(i).value = ""));
  hide("userMsg"); refresh();
}

/* ---------------- 오늘 현황 ---------------- */
async function refresh() {
  if (!userId) {
    $("summary").replaceChildren(el("div", { class: "empty", text: "먼저 내 정보를 저장하세요." }));
    $("meals").replaceChildren(el("div", { class: "empty", text: "아직 기록이 없습니다." }));
    $("todayLabel").textContent = "";
    return;
  }
  const [s, m] = await Promise.all([api(`${NUT}/users/${userId}/summary`), api(`${NUT}/users/${userId}/meals`)]);
  if (s.status === 404) { newUser(); return show("userMsg", "저장된 사용자 정보를 찾지 못해 새로 시작합니다.", true); }
  if (!s.ok) return;
  $("todayLabel").textContent = s.data.date;

  const box = el("div");
  for (const [key, n] of Object.entries(s.data.nutrients)) {
    const [label, unit] = LABELS[key];
    const isLimit = n.kind === "limit";
    const pct = n.target ? (n.consumed / n.target) * 100 : 0;
    const cls = isLimit ? (pct >= 100 ? "over" : pct >= 80 ? "warn" : "") : "";
    let remText, remCls = "rem";
    if (isLimit) {
      if (n.remaining < 0) { remText = `상한을 ${fmt(-n.remaining)}${unit} 넘었어요`; remCls += " over"; }
      else remText = `앞으로 ${fmt(n.remaining)}${unit}까지 먹어도 돼요`;
    } else {
      remText = n.remaining > 0 ? `앞으로 ${fmt(n.remaining)}${unit} 더 먹어야 해요` : "오늘 목표를 채웠어요";
    }
    box.append(el("div", { class: "nutri" },
      el("div", { class: "top" },
        el("span", {}, el("b", { text: label }), el("span", { class: "tag", text: isLimit ? "상한" : "목표" })),
        el("span", { text: `${fmt(n.consumed)} / ${fmt(n.target)} ${unit}` })),
      el("div", { class: "track" }, el("div", { class: "fill " + cls, style: `width:${Math.min(pct, 100)}%` })),
      el("div", { class: remCls, text: remText })));
  }
  $("summary").replaceChildren(box);

  const list = m.ok ? m.data.meals : [];
  if (!list.length) return $("meals").replaceChildren(el("div", { class: "empty", text: "아직 기록이 없습니다." }));
  $("meals").replaceChildren(...list.map((x) => {
    const del = el("button", { class: "ghost small", text: "삭제" });
    del.onclick = async () => { await api(`${NUT}/meals/${x.id}`, { method: "DELETE" }); refresh(); };
    return el("div", { class: "meal" },
      el("span", { text: `${x.name} × ${fmt(x.servings)}  ·  ${fmt(x.calories)} kcal` }), del);
  }));
}

/* ---------------- 식품 조회 ---------------- */
function resetFoodPanels() { $("foodBox").className = "hidden"; $("regBox").className = "hidden"; hide("ocrMsg"); }

async function lookup() {
  const code = $("barcode").value.replace(/\s|-/g, "");
  resetFoodPanels();
  if (!/^\d{6,20}$/.test(code)) return show("lookupMsg", "바코드는 숫자 6~20자리로 입력해 주세요.", true);
  currentBarcode = code;
  show("lookupMsg", "조회 중입니다…");
  const r = await api(`${FOOD}/lookup/${code}`);
  if (r.ok) {
    const f = r.data.food;
    hide("lookupMsg");
    $("fName").textContent = f.name;
    $("fMeta").textContent = [f.brand, f.serving_desc, r.data.from === "db" ? "저장된 정보" : "외부 API에서 가져옴"].filter(Boolean).join(" · ");
    $("fChips").replaceChildren(...[["calories"],["carbs_g"],["protein_g"],["fat_g"],["sugar_g"],["sodium_mg"]]
      .map(([k]) => el("span", { class: "chip", text: `${LABELS[k][0]} ${fmt(f[k])}${LABELS[k][1]}` })));
    $("foodBox").className = ""; $("servings").value = 1;
  } else if (r.status === 404 && r.data && r.data.need_ocr) {
    show("lookupMsg", "외부 API에 없는 제품이에요. 영양성분표 사진을 올리거나 직접 입력해 등록해 주세요.");
    ocrUsed = false;
    ["rName","rServing","rCal","rCarb","rProt","rFat","rSugar","rNa"].forEach((i) => ($(i).value = ""));
    $("photo").value = ""; $("regBox").className = "";
  } else {
    show("lookupMsg", detailOf(r), true);
  }
}

async function addMeal(barcode, servings) {
  if (!userId) { show("lookupMsg", "먼저 위에서 내 정보를 저장해 주세요.", true); return false; }
  const r = await api(`${NUT}/users/${userId}/meals`, jsonOpts("POST", { barcode, servings }));
  if (!r.ok) { show("lookupMsg", detailOf(r), true); return false; }
  return true;
}

async function runOcr() {
  const file = $("photo").files[0];
  if (!file) return show("ocrMsg", "사진을 먼저 선택해 주세요.", true);
  show("ocrMsg", "사진을 읽는 중입니다…"); $("runOcr").disabled = true;
  const fd = new FormData(); fd.append("barcode", currentBarcode); fd.append("image", file);
  const r = await api(`${FOOD}/ocr`, { method: "POST", body: fd });
  $("runOcr").disabled = false;
  if (!r.ok) {
    return show("ocrMsg", r.status === 503 ? "OCR 기능이 아직 설정되지 않았어요. 아래에 직접 입력해 주세요." : detailOf(r), true);
  }
  const d = r.data.draft, set = (id, v) => { if (v !== null && v !== undefined) $(id).value = v; };
  set("rServing", d.serving_desc); set("rCal", d.calories); set("rCarb", d.carbs_g);
  set("rProt", d.protein_g); set("rFat", d.fat_g); set("rSugar", d.sugar_g); set("rNa", d.sodium_mg);
  ocrUsed = true;
  const miss = r.data.missing.map((k) => LABELS[k][0]);
  show("ocrMsg", miss.length ? `못 읽은 항목: ${miss.join(", ")} — 직접 입력해 주세요. 읽은 값도 꼭 확인하세요.`
                             : "다 읽었어요. 포장지와 같은지 확인해 주세요.", miss.length > 0);
}

async function saveFood() {
  const num = (id) => ($(id).value === "" ? 0 : +$(id).value);
  const name = $("rName").value.trim();
  if (!name) return show("ocrMsg", "제품명을 입력해 주세요.", true);
  if ($("rCal").value === "") return show("ocrMsg", "열량을 입력해 주세요.", true);
  const body = {
    barcode: currentBarcode, name, serving_desc: $("rServing").value.trim() || null,
    calories: num("rCal"), carbs_g: num("rCarb"), protein_g: num("rProt"), fat_g: num("rFat"),
    sugar_g: num("rSugar"), sodium_mg: num("rNa"), source: ocrUsed ? "ocr" : "manual",
  };
  const r = await api(`${FOOD}/foods`, jsonOpts("POST", body));
  if (!r.ok) return show("ocrMsg", detailOf(r), true);
  if (!(await addMeal(currentBarcode, +$("rServings").value || 1))) return;
  resetFoodPanels(); show("lookupMsg", `'${name}'을(를) 저장하고 오늘 기록에 추가했어요.`);
  $("barcode").value = ""; refresh();
}

$("saveUser").onclick = saveUser;
$("newUser").onclick = newUser;
$("lookup").onclick = lookup;
$("barcode").addEventListener("keydown", (e) => { if (e.key === "Enter") lookup(); });
$("runOcr").onclick = runOcr;
$("saveFood").onclick = saveFood;
$("addMeal").onclick = async () => {
  if (await addMeal(currentBarcode, +$("servings").value || 1)) {
    resetFoodPanels(); show("lookupMsg", "오늘 기록에 추가했어요."); $("barcode").value = ""; refresh();
  }
};

(async () => {
  if (userId) {
    const r = await api(`${NUT}/users/${userId}`);
    if (r.ok) fillUserForm(r.data.user); else { userId = null; }
  }
  refresh();
})();
</script>
</body>
</html>
EOF

echo "완료. 다음 명령으로 다시 빌드하세요: sudo docker compose up -d --build"
echo "그다음 브라우저에서 http://localhost:8000 을 여세요."
