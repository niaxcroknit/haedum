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
