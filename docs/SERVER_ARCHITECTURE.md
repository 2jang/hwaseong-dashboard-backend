# 서버 아키텍처

> 대상: `server/` · `analysis/` · `main.py` · `docker-compose.yml`
> 함께 보기: [API_SPEC.md](API_SPEC.md) (계약) · [DB_SCHEMA.md](DB_SCHEMA.md) (저장소)
>
> 산출 수식의 정본은 [README §4](../README.md#4-산출-로직) 입니다. 이 문서는 **그 수식이
> 어떤 프로세스를 거쳐 응답이 되는가**만 다룹니다.

---

## 한눈에

```
 ┌─ 오프라인 (사람이 돌린다) ────────────────────────────────────────────┐
 │  공공 API · SGIS SHP · 교통카드 CSV                                   │
 │        │                                                              │
 │        ▼  analysis/00~04_*.py         수집 → 격자 공간조인 → D·S·MI    │
 │  dataset_hwaseong/*.csv                                               │
 │        │                                                              │
 │        ▼  analysis/05_load.py         계약 확정                       │
 │  server/static/*.json  ← 21개 파일 · 5.9MB · 저장소에 커밋됨           │
 └────────┬──────────────────────────────────────────┬───────────────────┘
          │ (기본)                                    │ analysis/06_load_db.py
          │                                           ▼
          │                                    PostgreSQL + PostGIS
          │                                    batch_* / admin_* / v_*
          │                                           │
          ▼                                           ▼
 ┌─ 런타임 (프로세스 안) ────────────────────────────────────────────────┐
 │  server/db.py  ──(DATABASE_URL 있으면 v_* / 없으면 JSON)──▶  DATA      │
 │                                                              (메모리)  │
 │  + analysis/05_simulate.py  (importlib 로 exec → DATA["sim"])         │
 │  + var/admin/*  관리자 오버라이드 주입                                 │
 │        │                                                              │
 │        ▼                                                              │
 │  server/main.py   FastAPI 13 경로   ─┐                                │
 │  server/admin.py  FastAPI 10 경로   ─┤─▶ 프론트 (hwaseong-dashboard)  │
 │  /data · /app     정적 마운트        ─┘                                │
 └───────────────────────────────────────────────────────────────────────┘
```

핵심 문장 하나: **런타임은 계산하지 않는다. 계산은 오프라인 배치가 끝내 두고, 서버는 그
결과를 메모리에 올려 조회·조합만 한다.** 예외는 둘 — 시뮬레이션/추천의 numpy 재계산과
AI 프록시.

---

## 1. 3계층

### L1 배치 파이프라인 `analysis/`

| 스크립트 | 하는 일 | 주요 산출 |
|---|---|---|
| `00_extract_hwaseong.py` | 전국 원본에서 화성시만 추출 | — |
| `01_fetch.py` | TAGO·경기버스 API 수집 | `routes.csv` `route_stops.csv` `stops_tago.csv` |
| `02_grid.py` | SGIS 격자 → 화성시 공간조인 + 읍면동 배정 | `grid_hwaseong.csv` `grid_spec.json` |
| `03_join.py` | 정류장·승하차·노선·유동인구를 격자에 안분(800m) | `grid_join.csv` `stops_hwaseong.csv` |
| `04_model.py` | D·S·MI·사분면·우선순위 | `grid_metrics.csv` **`norm_stats.json`** |
| `05_load.py` | **계약 확정** — 정적 JSON 생성 | `server/static/*.json` |
| `05_simulate.py` | 시뮬 엔진 (서버가 모듈로 로드) | — |
| `06_load_db.py` / `06_verify_db.py` | JSON → PG 적재 / JSON·DB 대조 | — |
| `07_validate.py` | 회귀·공간 CV·정성 대조 | `validation.json` |
| `08~10_*.py` | 노선 경로·운행정보·OD 보강 | `route_path.csv` `od_quarter_*.csv` |

`params.py` 가 단가·반경·계수의 코드 정본이고, 서버(`admin.PARAMS`)와 파이프라인이
**같은 파일**을 읽습니다.

> **`norm_stats.json` 이 이 계층의 산출물 중 가장 중요합니다.** 정규화 기준을 배치 없는
> 상태에서 한 번만 잡아 고정한 값이고, 런타임 시뮬레이션이 이것을 재계산하지 않고 그대로
> 씁니다. 재계산하면 배치 전후 KPI 를 서로 다른 자로 재게 됩니다.

### L2 계약 JSON `server/static/`

| 파일 | 내용 | 크기 |
|---|---|---|
| `grid_{am,day,pm,night}.json` | 평일 격자 786셀 + KPI | 각 ~383KB |
| `grid_{...}_we.json` | 주말 4벌 | 각 ~383KB |
| `priorities_*.json` (8벌) | 우선순위 스냅샷 (서버는 `/grid` 에서 직접 계산) | 각 ~4KB |
| `meta.json` | 지역·격자 제원·수식 계수·단가·데이터 품질 | 127KB |
| `stops.json` `routes.json` `profiles.json` | 정류장·노선·정류장 시간대 프로파일 | 0.6 / 0.4 / 1.8MB |

**저장소에 커밋돼 있습니다.** 클론만 하면 DB 도 API 키도 없이 서버가 뜨는 이유이고,
동시에 "화면 숫자가 언제 만든 것인가"가 git 이력으로 추적되는 이유입니다.

### L3 서빙 `server/`

| 모듈 | 줄 수 | 책임 |
|---|---|---|
| `main.py` | 2,702 | 공개 13경로 · 시뮬/추천 엔진 래핑 · AI 프록시 · 시나리오 공유 |
| `admin.py` | 1,675 | 관리자 10경로 · 파라미터/격자 오버라이드 · 최신화 잡 · 업로드 |
| `db.py` | 207 | PG `v_*` 뷰 → `DATA` 복원 (계약 JSON 과 **바이트까지** 같아야 함) |

---

## 2. 기동 순서

`python main.py` → `_check_deps()` → `_regen_static()` → `uvicorn.run(workers=1)`

그다음 `server/main.py` 의 `lifespan` 이 **이 순서대로** 돕니다. 순서가 계약입니다.

```
1. DATA.update(_build_data_snapshot())
     ├ db.load_all()          DATABASE_URL 있으면 v_* 에서
     │   └ 실패/부재 → _load_json()   server/static/*.json
     ├ src["cells"]           격자 id → 셀 인덱스 (wd/we 각각)
     ├ 05_simulate.py 를 새 모듈 객체로 exec       ← importlib.reload() 안 씀
     ├ meta.costCompare 보충
     └ _source / _loadedAt 기록
2. admin.init(...)                    DATA·COST_KRW·PERIODS 주입
3. admin.apply_runtime_params()       ★ 반드시 1 직후
4. admin.apply_grid_overrides()       스냅샷 원값 위에 사람 수정 덮어쓰기
5. admin.warn_if_open()               ADMIN_TOKEN 미설정 경고
```

**3번이 왜 반드시 1 직후인가.** `apply_runtime_params()` 하나가 서버 상수(`COST_KRW`) ·
시뮬 엔진 모듈 속성 · 메모리 `meta` 를 **한 번에** 갱신합니다. 나눠서 하면 같은 화면에
클라이언트 합계와 서버 breakdown 이 다른 비용으로 표시됩니다. 재적재(`/admin/refresh`)
직후에도 같은 이유로 다시 불러야 합니다 — 새로 exec 된 시뮬 모듈은 기본값으로 돌아가
있기 때문입니다.

**시뮬 엔진을 `importlib.reload()` 로 갈지 않는 이유.** 스레드풀에서 진행 중인
`/simulations` 가 절반만 갱신된 모듈 전역을 볼 수 있습니다. 매번 새 모듈 객체를 exec
하고, 구 모듈은 진행 중 요청의 참조가 끊기면 GC 됩니다. exec 중 기준선 assert 가
실패하면 예외가 나고 **기존 `DATA` 는 손대지 않았으므로 서빙은 이전 상태로 계속**됩니다.

---

## 3. 데이터 출처 이중화

```
DATABASE_URL 있음 + psycopg2 있음 + 연결 성공  →  v_* 뷰      (_source = "db")
그 외 어느 하나라도 실패                        →  계약 JSON  (_source = "json")
```

두 경로는 **키 순서까지 같은 것**을 돌려줘야 합니다. `/api/v1/priorities` 가
`priorityScore` 로 정렬할 때 Python 의 안정 정렬이라 동점 격자의 순위를 배열 순서가
가르기 때문입니다. 대조 도구가 `analysis/06_verify_db.py` 이고, 종료 코드가 다른 항목
수입니다.

실패는 조용히 넘어가지 않습니다 — DB 를 켰다고 믿으면서 실제로는 JSON 을 읽는 상태가
가장 나쁘기 때문에 `db.warn()` 이 stderr 로 크게 찍고, `GET /admin/status` 의
`data.source` 로도 노출됩니다.

---

## 4. 미들웨어 스택

등록 순서(= 실행 역순)입니다.

| 층 | 설정 | 근거 |
|---|---|---|
| CORS | `allow_origins=["*"]`, `allow_methods=["GET","POST"]` | Pages 배포본이 EC2 백엔드를 호출. PUT 을 쓰면 교차 출처 프리플라이트가 막혀 프론트도 GET/POST 만 씀 |
| GZip | `minimum_size=1024`, **`compresslevel=6`** | 기본 9 대비 바이트 7.5% 손해 / CPU 2.07배 이득. 워커 1개 + t2.small(vCPU 1) 환경에서 동시접속 한계를 약 2배로 |
| 업로드 본문 상한 | `/api/v1/admin/upload` 만 32MB | FastAPI 는 본문을 **전부 버퍼링한 뒤** 핸들러를 부른다 — 라우트 안의 크기 검사는 이미 다 받은 뒤의 사후 통보 |

정적 마운트 둘:

| 경로 | 대상 | 비고 |
|---|---|---|
| `/data` | `server/static/` | 프론트 폴백 (`/api/v1/grid` 실패 시 `/data/grid_am.json`) |
| `/app` | `../hwaseong-dashboard` | 형제 폴더에 프론트가 있을 때만. 개발 편의로 `Cache-Control: no-store` |

루트 `/` 는 404 입니다.

---

## 5. 동시성 모델

**워커 1개입니다.** `main.py` 가 `workers=1` 을 명시합니다 — 시뮬 엔진 프로세스를
공유할 수 없고 최신화 잡(`JOB`)이 프로세스 지역 상태이기 때문입니다.

| 경로 | 핸들러 | 어디서 도는가 |
|---|---|---|
| 조회 (`/meta` `/grid` `/stops` …) | `def` | anyio 스레드풀 — 메모리 조회라 즉시 반환 |
| `/simulations` `/recommendations` | `def` | anyio 스레드풀 — **numpy 재계산. 가장 오래 무는 경로** |
| `/reports/draft` `/chat` | `async def` | 이벤트 루프 — 스레드를 아예 점유하지 않음 |
| `/admin/refresh` | `async def` + 백그라운드 태스크 | 서브프로세스로 파이프라인 실행 |

**AI 경로만 async 로 바꾼 이유.** 전부 `def` 이던 때는 AI 호출 하나가 수십 초 스레드를
붙들면 그 시간만큼 `/grid`·`/meta` 같은 조회까지 멎었습니다. 발표장에서 여러 명이 동시에
챗봇을 두드리면 화면 전체가 굳는 종류의 사고입니다.

**레이트리밋 대신 대기열.** IP 당 제한을 넣었다가(`53073f2`) 되돌렸습니다(`094ebeb`) —
행사장 WiFi 뒤 심사위원 여럿이 같은 IP 로 잡혀 정상 사용자가 429 를 봅니다. 지금은
거절하지 않고 줄을 세웁니다.

| 환경변수 | 기본 | 뜻 |
|---|---|---|
| `AI_MAX_CONCURRENCY` | 6 | 동시 AI 호출 슬롯 (`asyncio.Semaphore`) |
| `AI_QUEUE_TIMEOUT_S` | 25 | 슬롯 대기 상한. 넘으면 `AIBusy` → 안내 문구 |
| `AI_REQUEST_TIMEOUT_S` | 120 | 프로바이더 호출 상한 |
| `AI_MAX_RETRIES` | 2 | 재시도 |
| `AI_THINKING_BUDGET` | 256 | thinking 토큰 상한 |
| `AI_CHAT_MAX_TOKENS` | 2048 | 챗봇 help 모드 전용 상한 (보고서는 `AI_MAX_TOKENS` 8192) |

> ⚠️ **알려진 비대칭:** AI 는 async 로 뺐지만 **CPU 를 가장 오래 무는 `/recommendations`
> 의 그리디는 여전히 `def`** 입니다. 워커 1개 + GIL 이라 동시 추천 요청이 서로 막습니다.
> 현재 규모(786격자)에서는 체감되지 않지만, 500m 격자로 세분화하면 먼저 드러날 자리입니다.

---

## 6. 상태 저장 위치

런타임이 **쓰는** 것은 전부 `var/` 아래입니다 (`HW_VAR_DIR` 로 이동 가능, compose
바인드 마운트라 재배포를 넘어 살아남습니다).

| 경로 | 내용 | 성격 |
|---|---|---|
| `var/admin/params_override.json` | 파라미터 오버라이드 정본 | 원자 교체(`os.replace`) |
| `var/admin/params_history.jsonl` | 변경 이력 | **append-only. 삭제 없음 — 되돌리기도 새 줄** |
| `var/admin/grid_override.json` | 격자 판정 오버라이드 | 원자 교체 |
| `var/scenarios/{id}.json` | 공유 시나리오 (상한 2,000건) | 원자 교체 |
| `var/uploads/` | 관리자 업로드 스테이징 | 오래된 것 정리(`_prune_uploads`) |

**`server/static/` 에는 절대 쓰지 않습니다.** 배치 소유와 사람 소유를 파일 단위로 가르는
것이 이 설계의 요점입니다 — 배치를 몇 번 돌려도 관리자 값이 살아남아야 합니다
([DB_SCHEMA.md](DB_SCHEMA.md) 의 소유권 분리를 파일로 이식한 것).

---

## 7. AI 프록시 구조

```
요청(provider=auto)
   └ _detect_provider()   .env AI_PROVIDER → 키가 있는 첫 프로바이더 순
        └ _resolve_model() 요청 모델 · 기본 모델 · 관리자 티어 검사
             └ _ai_slot()  세마포어 (AI_MAX_CONCURRENCY)
                  └ _ai_client(provider)   프로세스에 하나만 만들어 재사용
                       ├ _astream_ai()  스트리밍 (chat, stream=true)
                       └ _acall_ai()    단발 (reports/draft, chat 비스트리밍)
                            └ 실패 시 openrouter 폴백 1회 (internal 프로바이더)
```

| 프로바이더 | 키 | 기본 모델 |
|---|---|---|
| `claude` | `ANTHROPIC_API_KEY` | `claude-sonnet-5` |
| `openai` | `OPENAI_API_KEY` | `gpt-5.6-sol` |
| `gemini` | `GOOGLE_API_KEY` | `gemini-3.1-pro-preview` |
| `openrouter` | `OPENROUTER_API_KEY` | 폴백 전용 — `/providers` 목록에 안 나옴 |

**AI 실패는 500 이 아닙니다.** 키가 없든, 호출이 실패하든, JSON 파싱이 깨지든
`/reports/draft` 는 **200 + 규칙 기반 폴백 초안**을, `/chat` 은 **200 + 안내 문구**를
돌려줍니다. 발표 중에 버튼이 깨지지 않는 것이 이 서버의 첫 번째 요구사항입니다.

**RAG 를 쓰지 않습니다.** 챗봇이 알아야 할 개념 지식은 `meta.json` 안 2,353자 +
`chat_kb.md` 를 더해도 1만 자 안팎이라 컨텍스트에 통째로 들어갑니다. 데이터 질문
("향남읍에서 3번째로 심한 격자")도 의미 유사도가 아니라 순위를 세는 문제라, 답에 필요한
것을 서버가 미리 추려 프롬프트에 싣습니다(`_chat_pack`).

> **미해결:** 보고서 경로는 시스템 프롬프트를 쓰지 않고 지시문·데이터·출력 예시를 user
> 메시지 하나로 이어붙입니다(3사 공통 코드를 위한 선택). `_validate_draft` 는 섹션 구조와
> 표 행 길이만 보고 **산문 속 수치는 대조하지 않습니다** — `_suspect_numbers` 가 입력에
> 없는 숫자를 경고로 붙이는 것이 현재의 방어 전부입니다.

---

## 8. 관리자 값이 화면에 도달하는 경로

```
POST /admin/params  {changes, reason}
   ├ 전건 검증 (알 수 없는 키 / locked 키 / 형·유한성 / 비용 ≤ 0)  ← all-or-nothing
   ├ var/admin/params_override.json      원자 교체
   ├ var/admin/params_history.jsonl      한 줄 추가
   └ apply_runtime_params()
        ├ COST_KRW          서버 상수
        ├ DATA["sim"].*     시뮬 엔진 모듈 속성
        └ DATA["meta"]      /meta 응답
```

편집 범위는 **런타임(A계급)만** 입니다 — 시뮬·추천이 요청 시점에 읽는 값이라 재계산이
필요 없습니다. 기준선에 구워지는 상수(가중치·컷·감쇠)는 읽기 전용으로만 노출합니다.
런타임에 바꾸면 `05_simulate` 의 기준선과 화면(grid JSON)이 즉시 갈라지고, 파이프라인
쪽만 바꾸면 기준선 assert 로 서버가 아예 안 뜹니다.

파라미터 21개 · 4개 그룹:

| 그룹 | 키 | scope |
|---|---|---|
| `effect` | `sim.headwayMult` · `sim.fstar.{am,day,pm,night}` · `sim.phi.{am,day,pm,night}` | runtime |
| `cost` | `cost.{stop,drt,freq}.krw` · `cost.defaultBudget` · `rec.maxPlacements` | runtime |
| `model` | `model.busTripRate` · `model.minFreqPerHour` | runtime |
| `baseline` | `baseline.{wFreq,dampExp,miClamp,eldCoef,covThresholdM}` | pipeline (읽기 전용) |

범위(min/max)는 두지 않습니다 — 극단값 실험은 운영자의 자유입니다(2026-08-26 제거).
저장 검증에는 형·유한성 검사와, 서버를 실제로 죽이는 값 하나(비용 ≤ 0 — 추천의 비용효율
ΔB̂/비용 나눗셈)만 남깁니다.

---

## 9. 최신화 잡 (`POST /admin/refresh`)

프로세스 지역 `JOB` 딕셔너리 하나가 상태입니다(워커 1개라 성립). 동시 실행은 409.

```
steps ⊂ {join, model, validate, load, db, reload}      실행은 항상 이 순서
   join     analysis/03_join.py      서브프로세스
   model    analysis/04_model.py
   validate analysis/07_validate.py
   load     analysis/05_load.py      → server/static/ 갱신
   db       analysis/06_load_db.py   → PG 적재
   reload   _build_data_snapshot() → apply_runtime_params() → apply_grid_overrides()
```

업로드 경로(`uploadId` 지정)면 `["join","model","validate","load","reload"]` 로 고정됩니다.
`reload` 만 서브프로세스 없이 인프로세스로 돕니다. 진행 상황은 `GET /admin/status` 의
`job` 블록(`logTail` 최근 40줄 포함)으로 폴링합니다.

> 재계산은 수 분 걸리고 워커가 1개라, **`ADMIN_TOKEN` 미설정 서버에서는 누구나 이걸 반복
> 트리거해 전 API 를 멎게 할 수 있습니다.** 공개 노출 시 토큰은 선택이 아닙니다.

---

## 10. 인증

| 대상 | 정책 |
|---|---|
| 공개 13경로 | 인증 없음 |
| `/admin/**` **GET** | 토큰 없이 열림 — 파라미터 대장·상태·이력은 공개 정보라는 판단 |
| `/admin/**` **POST** | `ADMIN_TOKEN` 이 설정돼 있으면 `Authorization: Bearer` 필수. 미설정이면 통과하되 기동 로그·화면 배너로 경고 |

- 토큰 비교는 `hmac.compare_digest`.
- 실패 잠금은 **전역 카운터**입니다. IP별 잠금은 행사장 NAT 오차단으로 롤백된 전례가
  있습니다(§5 의 레이트리밋과 같은 이유).
- `auth.fail` 이력에는 접속 IP 가 들어가므로 `GET /admin/history` 에서 **쓰기 권한이 있을
  때만** 보입니다.

---

## 11. 배포

`docker-compose.yml` 서비스 셋:

| 서비스 | 이미지 | 비고 |
|---|---|---|
| `api` | 로컬 빌드(`Dockerfile`) | uvicorn workers=1 |
| `caddy` | `caddy:2-alpine` | TLS · `request_body` 상한 |
| `db` | `postgis/postgis:16-3.4-alpine` | **`profiles: ["db"]`** — `--profile db` 없이는 안 뜸(기본 기동 보호) |

DB 컨테이너가 **빈 볼륨으로 처음 뜰 때만** `server/schema_ops.sql` 이
`docker-entrypoint-initdb.d` 로 자동 실행됩니다. 그 뒤로는 `analysis/06_load_db.py` 가
매번 같은 파일을 통째로 다시 실행하므로 스키마는 멱등이어야 합니다
([DB_SCHEMA.md](DB_SCHEMA.md) 의 "구버전 따라잡기" 블록).

---

## 12. 정리

### 12.1 해결 완료

| 문제 | 무엇을 바꿨나 | 검증 결과 |
|---|---|---|
| AI 호출이 조회 API 까지 멎게 함 | 핸들러 `def` → `async def` · SDK 를 `AsyncAnthropic`/`AsyncOpenAI` 로 교체 · 클라이언트를 프로세스당 1개 재사용 · 스트리밍 수신 | AI 경로가 anyio 스레드풀을 점유하지 않음. 동시 호출은 세마포어(6)로 묶고 대기 상한 25초 |
| IP 레이트리밋이 정상 사용자를 차단 | IP별 제한 철회(`53073f2` → `094ebeb`), 거절 대신 **대기열**(세마포어)로 전환 | 같은 IP 뒤 다수 사용자가 429 를 보지 않음. 슬롯을 못 잡으면 500 이 아니라 안내 문구 |
| 대용량 응답 직렬화 비용 | `jsonable_encoder` 재귀 검사를 우회해 `json.dumps` 직행 (`allow_nan=False` 유지) | `grid_am.json`(786셀) 5회 중앙값 **34.7ms → 4.6ms**, 출력 바이트·SHA1 동일 |
| gzip 기본 레벨 9 의 CPU 비용 | `compresslevel=6` 명시 | 20회 측정 중앙값 **10.9ms → 6.2ms**(1.78배), 바이트 +8.1%. 압축 해제 결과 원본과 동일 |
| 관리자 수정이 배치 재실행으로 소멸 | 소유권 분리 — 오버라이드를 `var/admin/` 에 두고 `server/static` 에 쓰지 않음 | 배치를 몇 번 돌려도 관리자 값 유지. 반영은 `apply_runtime_params()` 한 곳 |
| `meta` 갱신 중 500 (`RuntimeError`) | 제자리 수정 → `deepcopy` 후 **단일 키 재바인딩**으로 교체 | 다른 스레드가 `json.dumps` 로 순회 중이어도 부분 관측 없음 |
| 관리자 콘솔이 무방비로 열림 | 읽기/쓰기 분리 — GET 공개, POST 는 `ADMIN_TOKEN` 요구. `hmac.compare_digest` · 실패 10회 시 10분 잠금 | 토큰 미설정 시 기동 로그·화면 배너로 경고 |

### 12.2 확인된 미해결

| 제약 | 현재 상태 | 실제 위험 |
|---|---|---|
| 워커 1개 | 시뮬 엔진 공유 불가 + `JOB` 이 프로세스 지역 | 수평 확장 불가. 재계산 중 전 API 지연 |
| `/recommendations` 가 sync `def` | AI 는 async 로 뺐지만 **CPU 를 가장 오래 무는 경로는 스레드풀에 남음** | 워커 1개 + GIL 이라 동시 추천 요청이 서로 막음. 786격자에서는 미체감, 500m 세분화 시 먼저 드러남 |
| `COST_KRW`·시뮬 속성이 제자리 갱신 | `meta` 만 swap-publish. 나머지는 읽기 잠금 없음 (§8) | 저장 시 수십 µs 동안 옛/새 단가가 섞인 응답 가능. 관측된 적 없으나 구조적으로 열림 |
| CORS `*` + 관리자 GET 공개 | 의도된 설계 | `/admin/status`·`/history` 가 전 세계에 열림 |
| `POST /scenarios` 무인증 쓰기 | `/simulations` 와 같은 신뢰 모델 | 디스크에 쓰는 유일한 공개 경로. 상한 2,000건이 유일한 백스톱 |
| 보고서 산문 수치 미검증 | `_validate_draft` 는 구조만 검사, `_suspect_numbers` 경고가 방어 전부 (§7) | 환각 수치가 경고와 함께 나갈 수 있음 |
| 폴백 발생 집계 없음 | 응답·화면에는 구분 표지가 있으나 서버 지표·로깅 없음 | "지난주 폴백이 몇 번인가"에 답할 수 없음 |
| gzip 의 처리량 효과 | **압축 연산 비용 감소까지만 측정됨** | "동시 접속 한계 2배"는 부하 실험 없이 주장할 수 없음 |
| `analysis/schema.sql` | 구 DuckDB 설계안이며 현행 아님 | 운영 스키마는 `server/schema_ops.sql` ([DB_SCHEMA.md](DB_SCHEMA.md)) |

### 12.3 향후 계획

| 할 일 | 방법 | 무엇이 해결되나 |
|---|---|---|
| 전체 요청 부하 실험 | 부하 도구로 동시 접속 대비 응답시간 측정 | gzip·직렬화 개선의 **처리량 효과**를 주장 가능 (현재는 연산 비용까지만) |
| `COST_KRW` 를 swap-publish 로 | 불변 dict 를 만들어 단일 참조 교체 | 설정 갱신 중 읽기 일관성 확보 |
| `/recommendations` 를 async 또는 프로세스 분리 | 그리디를 워커 프로세스로 빼거나 계산을 청크로 | 동시 추천 요청이 서로 막지 않음 |
| 폴백 카운터·구조화 로깅 | 프로바이더별 성공/폴백 집계 | 운영 중 AI 품질 추적 |
| 보고서 산문 수치 대조 가드 | 본문 숫자를 입력 데이터와 대조해 차단 | 현재 경고 수준을 차단 수준으로 |
