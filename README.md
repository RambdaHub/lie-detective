# 거짓말 탐정

네 명의 목격자 중 한 명은 가짜입니다. 링크로 모여 즐기는 4인 추리 웹게임입니다.

- 화면: `index.html`, `style.css`, `app.js` (GitHub Pages, 빌드 없음)
- 서버: Supabase. `supabase/migrations`의 SQL을 번호순으로 적용합니다.
- 준비: Supabase의 Authentication에서 익명 로그인(Allow anonymous sign-ins)을 켭니다.
- `config.js`에는 공개용 키만 둡니다. `service_role` 키는 어디에도 넣지 않습니다.

역할, 정답, 진행 중인 투표는 서버 함수에서만 처리합니다. 정답은 매판 서버가 무작위로 뽑으므로 이 저장소에는 정답이 없습니다.

한 기기에서 시험할 때는 주소에 `?p=1`부터 `?p=4`까지 붙이면 각각 다른 사람으로 접속합니다. 예: `?p=2#초대코드`
