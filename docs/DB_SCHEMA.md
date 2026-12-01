# DB 스키마

> 정본: **`server/schema_ops.sql`** (PostgreSQL 16 + PostGIS 3.4)
> 적재: `python analysis/06_load_db.py` · 대조: `python analysis/06_verify_db.py`
> 함께 보기: [SERVER_ARCHITECTURE.md](SERVER_ARCHITECTURE.md) · [API_SPEC.md](API_SPEC.md)

> ⚠️ **`analysis/schema.sql` 은 현행이 아닙니다.** 초기 2인 분업용 DuckDB 설계안이고
> (`stg_*` / `dim_*` / `mart_*`), 지금 코드는 아무도 읽지 않습니다. 컬럼명·테이블명이
> 다르므로 그 파일을 기준으로 작업하면 안 됩니다.

---

## 1. DB 는 선택사항입니다

```
DATABASE_URL 없음  →  server/static/*.json 을 읽음     ← 기본값
DATABASE_URL 있음  →  v_* 뷰를 읽음
```

DB 를 켜는 유일한 이유는 **관리자 격자 판정 오버라이드를 SQL 로 관리**하고 공간 질의를
쓰기 위해서입니다. 켜지 않아도 서버는 완전히 동작하고, 관리자 오버라이드도 파일
(`var/admin/grid_override.json`)로 같은 기능을 합니다.

```bash
docker compose --profile db up -d      # --profile db 없이는 DB 가 안 뜹니다
pip install psycopg2-binary            # 없으면 DATABASE_URL 을 켜도 조용히 JSON 으로 갑니다
python analysis/06_load_db.py          # 계약 JSON → DB
python analysis/06_verify_db.py        # JSON 과 DB 가 같은 값인지 (종료 코드 = 다른 항목 수)
```

---

## 2. 소유권 분리

이 스키마의 전부입니다.

| 접두사 | 소유자 | 규칙 |
|---|---|---|
| `batch_*` | 배치 파이프라인 | 매번 **TRUNCATE 후 통째로 다시 적재**. 사람이 수정 금지 |
| `admin_*` | 사람(관리자) | 배치가 **조회조차 안 함**. append-only, 되돌리기는 DELETE 가 아니라 `revoked_at` |
| `v_*` | 합성 뷰 | **API 는 이것만 읽음** (`server/db.py` 가 `v_grid_cell` 만 조회) |
| `rt_*` | 실시간 워커 | TTL 캐시. 영구 보관 안 함 |

분리하지 않으면 관리자 수정 기능에서 가장 흔한 사고가 납니다 — **관리자가 화요일에
수정 → 수요일 배치 재실행 → 수정 소멸, 아무도 모름.**

`06_load_db.py` 의 TRUNCATE 목록에 `admin_grid_override` 가 빠져 있는 것은 실수가
아닙니다. 같은 이유로 `admin_grid_override` 에는 `batch_grid` 로 가는 **외래키를 두지
않습니다** — 격자가 TRUNCATE 돼도 override 가 따라 지워지면 안 되기 때문입니다.

---

## 3. `json` 과 `jsonb` 를 섞어 쓰는 규칙

실수가 아닙니다. `jsonb` 는 객체의 **키 순서를 보존하지 않습니다**(길이·바이트순으로
재정렬하고 공백도 버립니다). 프론트로 그대로 나가는 문서를 `jsonb` 에 넣으면 되돌려 읽을
때 `{"mi":…,"demand":…}` 가 `{"mi":…,"flow":…}` 순으로 바뀌어 **응답 바이트가 달라집니다.**

| 성격 | 타입 | 예 |
|---|---|---|
| 통과만 하는 문서 | `json` | `bins` · `kpi` · `meta.doc` · `profile.doc` · `route.path` · `route.ops` |
| 안에서 질의·집계하는 것 | `jsonb` | `admin_grid_override` 집계 · `batch_run.row_counts` · `scenario.placements` |

통과 문서를 `jsonb` 로 "정리"하지 마세요. 조용히 응답이 바뀝니다.

---

## 4. 배치 소유 테이블

### `batch_run` — 실행 이력

| 컬럼 | 타입 | 비고 |
|---|---|---|
| `id` | `BIGSERIAL` PK | |
| `started_at` / `finished_at` | `TIMESTAMPTZ` | |
| `status` | `TEXT` | `running` \| `success` \| `failed` |
| `row_counts` | `JSONB` | 테이블별 적재 건수 |
| `note` | `TEXT` | |

"이 화면의 숫자는 언제 만든 것인가"의 답이고, 모든 `batch_*` 가 `batch_run_id` 로 이걸
가리킵니다.

### `batch_grid` — 격자 (시간대 무관 속성)

| 컬럼 | 타입 | 비고 |
|---|---|---|
| `grid_id` | `TEXT` **PK** | 예 `다마1234` |
| **`ord`** | `INTEGER` NOT NULL | **계약 JSON 의 배열 순서. 장식이 아닙니다 — §7 참고** |
| `name` `region` `region_code` `region_kind` | `TEXT` | 표시명·읍면동 |
| `lon` `lat` | `DOUBLE PRECISION` | 중심점 |
| `elderly_ratio` | `DOUBLE PRECISION` | |
| `nearest_stop_id` | `TEXT` | `batch_stop.stop_id` 와 문자열이 정확히 같아야 함 |
| `geom` | `GEOMETRY(Polygon, 4326)` | 중심점 + `meta.grid.sizeMeters` 로 적재기가 생성. GIST 인덱스 |

위 9개 필드가 4시간대 전부에서 동일함을 실측 확인해 분리했습니다. 시간대별로 변하는 것은
전부 아래로 갑니다.

### `batch_grid_metrics` — 격자 × 시간대 × 요일

PK `(grid_id, period, daytype)`

| 컬럼 | 타입 | 비고 |
|---|---|---|
| `period` | `TEXT` CHECK | `am` \| `day` \| `pm` \| `night` |
| `daytype` | `TEXT` CHECK, 기본 `'wd'` | `wd` \| `we` — 화면의 요일 토글 축 |
| `demand` `supply` | `INTEGER` | **D×100 · S×100** (화면 표기 단위 그대로) |
| `z_demand` `z_supply` | `DOUBLE PRECISION` | |
| `mi` | `DOUBLE PRECISION` | 미스매칭 지수 |
| `flow` `flow_trips_per_day` | `DOUBLE` / `INTEGER` | 잠재 통행량 |
| `coverage` | `DOUBLE PRECISION` | **600m 기준** (`grid_join.csv` 의 800m 컬럼과 다름) |
| `quadrant` | `TEXT` | `need` \| `over` \| `drt` \| `ok` \| `mid` |
| `action` | `TEXT` | `NEW_STOP` \| `ADD_FREQ` \| `DRT` |
| `priority_score` | `DOUBLE PRECISION` | need 격자에만 부여, 나머지 0 |
| `bins` | `JSON` NOT NULL | 색 구간 4종(mi/demand/supply/flow). 질의 대상이 아니라 통째로 |

관리자가 고치고 싶어하는 값이 전부 여기 있습니다 → `admin_grid_override` 가 이 테이블의
컬럼을 덮어씁니다.

### `batch_grid_period` — 시간대별 상수

PK `(period, daytype)` · `mi_thresholds JSON`

> ⚠️ **KPI(`needCells`·`needShare`·잠재수요…)는 일부러 여기 두지 않습니다.** 격자에서
> 세면 나오는 값을 따로 저장하면, 관리자가 어떤 칸을 `need` 로 고쳤을 때 **지도에는 붉은
> 칸이 하나 늘고 상단 KPI 는 그대로인 화면**이 나옵니다(실제로 그렇게 나왔고 그래서
> 뺐습니다). `server/db.py` 의 `_kpi()` 가 합쳐진 값에서 셉니다.

### `batch_meta` — 설정 문서

`id SMALLINT PK CHECK (id = 1)` · `doc JSON NOT NULL`

`meta.json` 통째로 한 행입니다. 행 데이터가 아니라 문서라 쪼개지 않습니다 — 10개 표로
쪼개도 질의할 일이 없고, 쪼개는 순간 프론트 계약과 어긋날 자리만 10군데 생깁니다.

### `batch_stop` / `batch_route` / `batch_stop_profile`

| 테이블 | PK | 주요 컬럼 |
|---|---|---|
| `batch_stop` | `stop_id` | `ord` · `ars_no` · `name` · `dong` · `lon` `lat` · `kind` · `routes JSON` · `boardings_per_day` · `geom GEOMETRY(Point,4326)` |
| `batch_route` | `route_id` | `ord` · `name` · `type` · `stop_ids JSON` · **`path JSON`** · `ops JSON` · `geom GEOMETRY(LineString,4326)` |
| `batch_stop_profile` | `stop_id` | `ord` · `doc JSON` (정류장 시간대 프로파일 통째로) |

**`path` 와 `geom` 의 관계:** `path` 는 `[[lon,lat],…]` 원본이고 `geom` 은 그것으로 만든
**조회용 사본**입니다. 프론트로 나가는 좌표는 항상 `path` 에서 나옵니다 — 왕복 변환으로
값이 흔들리지 않게 하기 위해서입니다.

**`ops` 를 개별 컬럼으로 풀지 않은 이유:** 노선 상세 화면이 통째로 쓰고 질의 대상이
아닙니다. 풀면 `09_augment_routes.py` 가 필드를 늘릴 때마다 스키마·적재기·리더 세 곳을
함께 고쳐야 하고, 하나만 빠지면 조용히 사라집니다.

---

## 5. 관리자 소유 테이블

### `admin_grid_override` — ★ 핵심

| 컬럼 | 타입 | 비고 |
|---|---|---|
| `id` | `BIGSERIAL` PK | |
| `grid_id` | `TEXT` NOT NULL | 외래키 **없음** (§2 참고) |
| `period` | `TEXT` CHECK, NULL 허용 | **NULL = 전 시간대** |
| `daytype` | `TEXT` CHECK, NULL 허용 | **NULL = 평일·주말 모두** |
| `field` | `TEXT` CHECK | `mi` \| `quadrant` \| `priority_score` \| `demand` \| `supply` \| `action` |
| `value_num` / `value_text` | `DOUBLE` / `TEXT` | 필드 종류에 맞는 쪽만 |
| **`reason`** | `TEXT` **NOT NULL** | "왜 사람이 모델 값을 고쳤는가"가 기록에 남아야 함 |
| `created_by` | `BIGINT` → `app_user(id)` | |
| `created_at` / `revoked_at` | `TIMESTAMPTZ` | **되돌리기는 DELETE 가 아니라 `revoked_at` 채우기** |

제약 둘:

```sql
-- 숫자 필드에 글자를, 글자 필드에 숫자를 넣는 사고를 스키마에서 막습니다
CONSTRAINT admin_grid_override_value_ck CHECK (
  (field IN ('mi','priority_score','demand','supply') AND value_num IS NOT NULL)
  OR (field IN ('quadrant','action') AND value_text IS NOT NULL)
);

-- 같은 칸·시간대·요일·필드에 살아 있는 override 는 하나뿐
CREATE UNIQUE INDEX admin_grid_override_one_live_ix
  ON admin_grid_override (grid_id, COALESCE(period,'*'), COALESCE(daytype,'*'), field)
  WHERE revoked_at IS NULL;
```

유니크 인덱스가 없으면 아래 `jsonb_object_agg` 에서 **어느 쪽이 이길지 정해지지 않습니다.**

### 그 외

| 테이블 | 용도 | 비고 |
|---|---|---|
| `app_user` | `email` · `password_hash` · `role`(`viewer`\|`admin`) | **현재 서버는 사용하지 않습니다** — 인증은 `ADMIN_TOKEN` 단일 토큰 |
| `scenario` | `slug` UNIQUE · `placements JSONB` | 공유 URL 의 실체. **현재는 `var/scenarios/*.json` 파일 구현** |
| `audit_log` | `action` · `target` · `payload JSONB` | 현재는 `params_history.jsonl` 이 대응 |
| `rt_bus_position` | PK `(route_id, plate_no)` · `updated_at` | 실시간 버스 위치 TTL 캐시. **미구현 — 워커 없음** |

> `app_user` · `scenario` · `audit_log` · `rt_bus_position` 은 **스키마에는 있지만 현재
> 코드가 쓰지 않습니다.** 파일 기반 구현이 먼저 들어갔고(§2 의 소유권 분리를 파일로
> 이식), DB 로 옮길 때 바로 쓸 수 있게 자리만 남겨 둔 것입니다.

---

## 6. 합성 뷰 — API 는 이것만 읽습니다

```
admin_grid_override ──┐
                      ├─▶ v_grid_override  (격자·시간대당 JSON 한 덩이)
                      │        │
batch_grid_metrics ───┴────────┴─▶ v_grid_metrics  (COALESCE 로 덮어쓰기)
                                          │
batch_grid ───────────────────────────────┴─▶ v_grid_cell  ← server/db.py 가 읽음
```

### `v_grid_override`

살아 있는 override 를 `(grid_id, period, daytype)` 당 `jsonb_object_agg` 로 한 덩이로
모읍니다.

> 필드마다 LEFT JOIN 을 하나씩 두는 방법도 있지만(예전 설계가 그랬습니다), 덮어쓸 수 있는
> 필드를 하나 늘릴 때마다 조인이 하나씩 붙습니다. 이렇게 모아 두면 아래 뷰에서
> `COALESCE` 한 줄만 늘고 **조인 수는 그대로 둘**입니다.

### `v_grid_metrics` — 우선순위 규칙

```
시간대 지정 override (sp)  >  전 시간대 override (gl)  >  배치 값 (m)
```

`daytype` 이 NULL 이면 평일·주말 모두에, 지정돼 있으면 그 요일에만 걸립니다.
`is_overridden` 불리언을 함께 내보내 화면이 "사람이 고친 칸"을 표시할 수 있게 합니다.

> **override 가 0건이면 이 뷰의 출력은 `batch_grid_metrics` 와 완전히 같습니다.**
> 그래야 JSON 모드와 바이트가 일치합니다.

### `v_grid_cell`

`batch_grid` ⨝ `v_grid_metrics`. `server/db.py` 가 `(period, daytype)` 별로 이 한 방을
`ORDER BY ord` 로 읽습니다.

---

## 7. `ord` 가 왜 있는가

**계약 JSON 의 배열 순서를 그대로 보존합니다.**

`/api/v1/priorities` 는 `priorityScore` 로 정렬하는데 Python 의 `sort` 가 **안정
정렬**이라, 점수가 같은 격자들의 순위를 **입력 순서**가 가릅니다. 순서가 달라지면 동점
구간의 1위가 조용히 바뀝니다. `batch_stop` · `batch_route` · `batch_stop_profile` 의
`ord` 도 같은 이유입니다 — **응답 바이트가 같아야 합니다.**

같은 맥락의 세부 사항 둘:

- `06_load_db.py` 가 `SET extra_float_digits = 3` 을 겁니다 (float 왕복 정확도).
- `-0.0` 을 `'-0'::float8` 로 캐스팅해 보냅니다. PostgreSQL 은 숫자 리터럴을 `numeric`
  으로 먼저 파싱하는데 `numeric` 에는 음수 0 이 없습니다. 계약 JSON 에는 `mi:-0.0` 이
  실제로 들어 있고(아주 작은 음수를 `round(x,4)` 한 결과), 놓치면 **DB 모드에서만** 값이
  `0.0` 으로 바뀌며 JS 의 `toFixed` 는 `"-0.00"` 과 `"0.00"` 을 다르게 찍습니다.

---

## 8. 구버전 따라잡기 (멱등)

`schema_ops.sql` 은 `06_load_db.py` 가 **매번 통째로** 실행합니다. 그런데
`CREATE TABLE IF NOT EXISTS` 는 이미 있는 테이블에 컬럼을 더해 주지 않습니다. 그래서
파일 안에 `DO $$ … $$` 블록이 있습니다 — 새 DB 에서는 전부 no-op 입니다.

| 따라잡는 것 | 이유 |
|---|---|
| `daytype` 컬럼 추가 (metrics · period · override) | 요일축이 뒤늦게 들어옴 |
| `batch_route.ops` 추가 | `09_augment_routes.py` 가 스키마보다 나중 |
| PK 재생성 (`daytype` 포함) | **빠져 있으면 평일 행이 주말 행을 덮어써 8벌이 4벌로 줄어듭니다** — 조용히 절반이 사라지는 종류 |

**뷰는 `DROP` 후 다시 만듭니다.** `CREATE OR REPLACE VIEW` 는 컬럼을 **끝에만** 더할 수
있어, `daytype` 을 중간에 끼운 지금 형태로는 기존 DB 에서 실패합니다
(`cannot change name of view column`). 뷰에는 데이터가 없으므로 지우고 다시 만드는 편이
안전합니다.

---

## 9. 인덱스

| 인덱스 | 대상 |
|---|---|
| `batch_grid_geom_ix` | `batch_grid USING GIST (geom)` |
| `batch_stop_geom_ix` | `batch_stop USING GIST (geom)` |
| `batch_route_geom_ix` | `batch_route USING GIST (geom)` |
| `batch_grid_metrics_period_ix` | `(period, daytype)` — 따라잡기 **뒤에** 생성 |
| `admin_grid_override_live_ix` | `(grid_id, period) WHERE revoked_at IS NULL` (부분) |
| `admin_grid_override_one_live_ix` | §5 의 유니크 인덱스 |

---

## 10. 스키마를 고칠 때

**세 파일이 같이 바뀌어야 합니다.** 셋이 어긋나면 API 응답이 조용히 달라집니다.

```
server/schema_ops.sql     정의
analysis/06_load_db.py    적재 (INSERT 컬럼 순서)
server/db.py              복원 (SELECT 컬럼 순서 = 계약 JSON 키 순서)
```

고친 뒤 확인:

```bash
python analysis/06_load_db.py
python analysis/06_verify_db.py     # 종료 코드 0 이어야 함
```

---

## 11. 정리

### 11.1 해결 완료

| 문제 | 무엇을 바꿨나 | 검증 결과 |
|---|---|---|
| 배치 재실행이 관리자 수정을 지움 | `batch_*`/`admin_*` 소유권 분리 + `v_*` 합성 뷰. `06_load_db.py` 의 TRUNCATE 대상에서 `admin_*` 제외, 외래키도 의도적으로 생략 | override 0건이면 `v_grid_metrics` 출력이 `batch_grid_metrics` 와 완전 동일 → JSON 모드와 바이트 일치 |
| 요일축 도입 시 주말 행이 절반 사라짐 | `daytype` 을 PK 에 포함. 구버전 DB 는 `DO $$` 블록이 PK 를 재생성 | PK `(grid_id, period, daytype)` 확인. 멱등이라 새 DB 에서는 no-op |
| 관리자 수정 뒤 KPI 가 안 따라감 | KPI 를 테이블에 저장하지 않고 `db.py` 의 `_kpi()` 가 **합쳐진 값에서 계산** | 지도의 need 칸이 늘면 상단 KPI 도 같이 갱신 |
| `jsonb` 가 응답 바이트를 바꿈 | 통과 문서는 `json`, 질의 대상만 `jsonb` 로 규칙 고정 (§3) | 키 순서 보존 → `06_verify_db.py` 통과 |
| 동일 대상에 override 가 둘 | `(grid_id, COALESCE(period,'*'), COALESCE(daytype,'*'), field)` 부분 유니크 인덱스 | `jsonb_object_agg` 의 승자가 결정적 |
| DB 모드에서만 `-0.0` 이 `0.0` 이 됨 | `'-0'::float8` 캐스팅 어댑터 + `extra_float_digits = 3` | JS `toFixed` 가 `"-0.00"`/`"0.00"` 을 다르게 찍는 문제 해소 |

### 11.2 확인된 미해결

| 항목 | 현재 상태 |
|---|---|
| `app_user` | 스키마에만 존재. 인증은 `ADMIN_TOKEN` 단일 토큰이라 사용자 개념이 없음 → `created_by` 는 항상 NULL |
| `scenario` | 파일 구현(`var/scenarios/`)이 실제 경로. 테이블은 미사용 |
| `audit_log` | `params_history.jsonl` 이 대응. 테이블은 미사용 |
| `rt_bus_position` | TTL 정리 워커가 없어 켜면 무한 증가 |
| DB 경로 자체 | 기본 배포는 계약 JSON. DB 모드는 **선택** 이고 운영 실적 없음 |

### 11.3 향후 계획

| 할 일 | 선행 조건 |
|---|---|
| `app_user` 기반 인증으로 전환 | 다중 사용자 요구가 실제로 생길 때. `created_by`·`audit_log.user_id` 가 그때 의미를 가짐 |
| 시나리오·이력을 파일 → DB 로 이관 | DB 를 기본 경로로 승격할 때. 계약(응답 바이트)은 그대로여야 함 |
| `rt_bus_position` 정리 워커 | 실시간 기능을 실제로 붙일 때 (`DELETE … WHERE updated_at < now() - interval '5 min'`) |
