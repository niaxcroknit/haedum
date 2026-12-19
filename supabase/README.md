# 해둠 가족 공유 데이터베이스

- 위치: Supabase 프로젝트 **trip-agree**(쿵짝트립과 같은 프로젝트), 서울 지역
- 해둠 테이블은 `haedum_` 으로 시작해서 쿵짝트립 테이블과 섞이지 않음
  - `haedum_families` 가족(초대 코드)
  - `haedum_members` 구성원(이름, 기기 비밀값의 해시)
  - `haedum_chores` 집안일 목록과 기록
- 테이블은 앱에서 직접 읽고 쓸 수 없음(RLS 켜짐, 정책 없음)
- 앱은 가족 코드 + 기기 비밀값으로 아래 함수만 부름
  `haedum_create_family`, `haedum_join_family`, `haedum_get`, `haedum_upsert_chore`,
  `haedum_mark_done`, `haedum_delete_chore`, `haedum_set_nickname`, `haedum_leave`
- 마지막 사람이 가족에서 나가면 그 가족 데이터 전체가 지워짐
- 한 가족 12명, 집안일 200개까지

앱 쪽 연결 정보는 `app/src/main/assets/index.html`의 `SB_URL`, `SB_KEY`(공개용 키).

## 웹 알림 (웹앱 전용)

안드로이드 앱은 폰 안에서 알림을 예약하지만, 웹앱(아이폰 홈 화면 등)은 그게 안 돼서 서버가 대신 보냄.

- `haedum_push_subs` 알림 켠 기기(푸시 주소·키, 시간대, 주기 있는 집안일, 가족 코드)
- 웹앱이 부르는 함수: `haedum_push_save`(켜기·목록 갱신), `haedum_push_remove`(끄기)
- 매시 5분 pg_cron → Edge Function `haedum-push`(`supabase/functions/haedum-push`)
  → 현지 시간 9시가 지났고 '1일 남음' 날부터 할 때까지 매일 아침 알림 1개 (매일 하는 일은 '오늘까지' 날부터)
- 집안일마다 알림 끄기: 기기별 `muted`(id 목록), 가족 목록이어도 내 알림만 꺼짐
- 가족 공유 중인 기기는 서버의 가족 목록을 보고 판단(다른 가족이 해둠을 누르면 알림 안 감)
- 푸시 서버가 404/410을 주면(알림 꺼짐·앱 삭제) 자동으로 지움, 다른 실패가 20번 쌓여도 지움
- 비밀값은 Supabase Vault: `haedum_vapid_jwk`, `haedum_cron_secret`
- VAPID 공개키는 `docs/index.html`의 `VAPID`
