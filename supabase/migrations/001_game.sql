-- 거짓말 탐정: 모든 데이터는 외부에 노출되지 않는 game 스키마에 두고 public 함수로만 접근한다.
create schema if not exists game;
revoke all on schema game from public, anon, authenticated;

create table game.cases(
  id text primary key, title text not null, intro text not null,
  facts jsonb not null check (jsonb_array_length(facts)=6), active boolean not null default true);

create table game.rooms(
  id uuid primary key default gen_random_uuid(), code text not null unique,
  created_by uuid not null, host_seat int, phase text not null default 'lobby',
  phase_started timestamptz not null default now(), phase_ends timestamptz,
  version bigint not null default 1, game_no int not null default 0, total_games int not null default 5,
  game_id uuid, ready int[] not null default '{}', used_cases text[] not null default '{}',
  notice text, created_at timestamptz not null default now(), last_active timestamptz not null default now());

create table game.players(
  room_id uuid not null references game.rooms on delete cascade, seat int not null check (seat between 0 and 3),
  uid uuid not null, nick text not null, score int not null default 0, gone boolean not null default false,
  last_seen timestamptz not null default now(), joined_at timestamptz not null default clock_timestamp(),
  primary key(room_id, seat), unique(room_id, uid));

create table game.games(
  id uuid primary key default gen_random_uuid(), room_id uuid not null references game.rooms on delete cascade,
  no int not null, case_id text not null references game.cases, round int not null default 1,
  status text not null default 'playing', candidates int[] not null default '{0,1,2,3}', ballot int not null default 1,
  accused int, result jsonb, created_at timestamptz not null default now());
create index on game.games(room_id);
create index on game.games(case_id);

create table game.secrets(
  game_id uuid primary key references game.games on delete cascade,
  fake_seat int not null, truth int[] not null, last_target int, last_guess int);

create table game.cards(
  game_id uuid not null references game.games on delete cascade, seat int not null, facts int[] not null,
  primary key(game_id, seat));

create table game.turns(
  game_id uuid not null references game.games on delete cascade, round int not null, asker int not null, target int not null,
  fact int check (fact between 0 and 5), answer int check (answer between 0 and 4), -- 4 = 못 봤어요
  primary key(game_id, round, asker), unique(game_id, round, target), unique(game_id, target, fact));

create table game.votes(
  game_id uuid not null references game.games on delete cascade, ballot int not null, voter int not null, target int not null,
  primary key(game_id, ballot, voter), check (voter<>target));

create table game.chat(
  id bigint generated always as identity primary key, game_id uuid not null references game.games on delete cascade,
  seat int not null, body text not null, at timestamptz not null default clock_timestamp());
create index on game.chat(game_id, id);

alter table game.cases enable row level security;
alter table game.rooms enable row level security;
alter table game.players enable row level security;
alter table game.games enable row level security;
alter table game.secrets enable row level security;
alter table game.cards enable row level security;
alter table game.turns enable row level security;
alter table game.votes enable row level security;
alter table game.chat enable row level security;

-- 내부 함수 -------------------------------------------------------------
create function game.bump(p_room uuid) returns void language plpgsql set search_path='' as $$
declare v bigint;
begin
  update game.rooms set version=version+1 where id=p_room returning version into v;
  perform realtime.send(jsonb_build_object('v',v),'changed','room:'||p_room::text,true); -- 비밀은 싣지 않는다
end $$;

create function game.set_phase(p_room uuid, p_phase text, p_secs int) returns void language plpgsql set search_path='' as $$
begin
  update game.rooms set phase=p_phase, phase_started=now(), ready='{}',
    phase_ends=case when p_secs is null then null else now()+make_interval(secs=>p_secs) end where id=p_room;
  perform game.bump(p_room);
end $$;

create function game.new_game(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; g uuid; c text; fake int; perm int[]; shifts int[]; miss int[]; i int; k int:=1;
begin
  select * into r from game.rooms where id=p_room;
  select id into c from game.cases where active and id<>all(r.used_cases) order by gen_random_uuid() limit 1;
  if c is null then
    update game.rooms set used_cases='{}' where id=p_room; r.used_cases:='{}';
    select id into c from game.cases where active order by gen_random_uuid() limit 1;
  end if;
  insert into game.games(room_id,no,case_id) values(p_room,r.game_no+1,c) returning id into g;
  fake:=floor(random()*4)::int;
  insert into game.secrets(game_id,fake_seat,truth)
    values(g,fake,(select array_agg(floor(random()*4)::int) from generate_series(1,6)));
  select array_agg(x order by gen_random_uuid()) into miss from generate_series(0,5) x;
  for i in 0..3 loop
    if i=fake then
      insert into game.cards select g,i,array_agg(x) from (select x from generate_series(0,5) x order by gen_random_uuid() limit 3) t;
    else
      insert into game.cards select g,i,array_agg(x) from generate_series(0,5) x where x<>miss[k]; k:=k+1;
    end if;
  end loop;
  select array_agg(x order by gen_random_uuid()) into perm from generate_series(0,3) x;
  select array_agg(x order by gen_random_uuid()) into shifts from generate_series(1,3) x;
  for k in 1..3 loop for i in 0..3 loop
    insert into game.turns(game_id,round,asker,target) values(g,k,perm[i+1],perm[(i+shifts[k])%4+1]);
  end loop; end loop;
  update game.rooms set game_id=g, game_no=game_no+1, used_cases=used_cases||c, notice=null where id=p_room;
  perform game.set_phase(p_room,'card',15);
end $$;

create function game.finish(p_room uuid) returns void language plpgsql set search_path='' as $$
declare g game.games; s game.secrets; caught boolean; bonus boolean:=false; pts int[]:='{0,0,0,0}'; i int; clues jsonb:='[]'; t record; passes int:=0;
begin
  select * into g from game.games where id=(select game_id from game.rooms where id=p_room);
  select * into s from game.secrets where game_id=g.id;
  caught := g.accused is not null and g.accused=s.fake_seat;
  if caught and s.last_guess is not null then
    bonus := not (s.last_guess = any(select unnest(facts) from game.cards where game_id=g.id and seat=s.last_target));
  end if;
  for i in 0..3 loop
    if i=s.fake_seat then pts[i+1]:=case when not caught then 3 when bonus then 1 else 0 end;
    else pts[i+1]:=(case when caught then 1 else 0 end)
      +(select count(*)::int from game.votes where game_id=g.id and ballot=g.ballot and voter=i and target=s.fake_seat); end if;
    update game.players set score=score+pts[i+1] where room_id=p_room and seat=i;
  end loop;
  -- 들킨 지점: 틀린 답, 두 번째 '못 봤어요', 다른 진짜와 겹친 '못 봤어요'
  for t in select * from game.turns where game_id=g.id and target=s.fake_seat order by round loop
    if t.answer=4 then
      passes:=passes+1;
      if passes>1 then clues:=clues||jsonb_build_object('type','double_pass','round',t.round,'fact',t.fact); end if;
      for i in select seat from game.cards where game_id=g.id and seat<>s.fake_seat and not (t.fact=any(facts)) loop
        clues:=clues||jsonb_build_object('type','same_pass','round',t.round,'fact',t.fact,'seat',i);
      end loop;
    elsif t.answer<>s.truth[t.fact+1] then
      clues:=clues||jsonb_build_object('type','wrong','round',t.round,'fact',t.fact,'answer',t.answer);
    end if;
  end loop;
  update game.games set status='done', result=jsonb_build_object('fake',s.fake_seat,'truth',to_jsonb(s.truth),'caught',caught,
    'accused',g.accused,'bonus',bonus,'lastTarget',s.last_target,'lastGuess',s.last_guess,'points',to_jsonb(pts),'clues',clues,
    'votes',(select coalesce(jsonb_object_agg(voter,target),'{}') from game.votes where game_id=g.id and ballot=g.ballot),
    'cards',(select jsonb_object_agg(seat,to_jsonb(facts)) from game.cards where game_id=g.id)) where id=g.id;
  perform game.set_phase(p_room,'result',45);
end $$;

create function game.tally(p_room uuid) returns void language plpgsql set search_path='' as $$
declare g game.games; s game.secrets; top int[]; tgt int;
begin
  select * into g from game.games where id=(select game_id from game.rooms where id=p_room);
  select * into s from game.secrets where game_id=g.id;
  with c as (select x seat,(select count(*) from game.votes v where v.game_id=g.id and v.ballot=g.ballot and v.target=x) n from unnest(g.candidates) x)
  select array_agg(seat order by seat) into top from c where n=(select max(n) from c);
  if cardinality(top)=1 then
    update game.games set accused=top[1] where id=g.id;
    if top[1]=s.fake_seat then
      select seat into tgt from game.cards k where game_id=g.id and seat<>s.fake_seat
        order by exists(select 1 from game.turns t where t.game_id=g.id and t.target=k.seat and t.answer=4), gen_random_uuid() limit 1;
      update game.secrets set last_target=tgt where game_id=g.id;
      perform game.set_phase(p_room,'last',15);
    else perform game.finish(p_room); end if;
  elsif g.ballot=1 then
    update game.games set ballot=2, candidates=top where id=g.id;
    perform game.set_phase(p_room,'revote',15);
  else perform game.finish(p_room); end if;
end $$;

create function game.next_phase(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; g game.games; s game.secrets; t record; f int;
begin
  select * into r from game.rooms where id=p_room;
  select * into g from game.games where id=r.game_id;
  select * into s from game.secrets where game_id=g.id;
  case r.phase
  when 'card' then perform game.set_phase(p_room,'ask',15);
  when 'ask' then
    for t in select * from game.turns where game_id=g.id and round=g.round and fact is null loop
      select x into f from generate_series(0,5) x
        where not exists(select 1 from game.turns o where o.game_id=g.id and o.target=t.target and o.fact=x)
          and (select count(*) from game.turns o where o.game_id=g.id and o.round=g.round and o.fact=x)<2
        order by gen_random_uuid() limit 1;
      update game.turns set fact=f where game_id=g.id and round=g.round and asker=t.asker;
    end loop;
    perform game.set_phase(p_room,'answer',20);
  when 'answer' then
    update game.turns u set answer=case when u.fact=any(c.facts) then s.truth[u.fact+1] else 4 end
      from game.cards c where c.game_id=g.id and c.seat=u.target and u.game_id=g.id and u.round=g.round and u.answer is null;
    perform game.set_phase(p_room,'reveal',5);
  when 'reveal' then
    if g.round<3 then update game.games set round=round+1 where id=g.id; perform game.set_phase(p_room,'ask',15);
    else perform game.set_phase(p_room,'talk',90); end if;
  when 'talk' then perform game.set_phase(p_room,'vote',20);
  when 'vote','revote' then perform game.tally(p_room);
  when 'last' then perform game.finish(p_room);
  when 'result' then
    if r.game_no>=r.total_games then perform game.set_phase(p_room,'final',null);
    elsif (select count(*) from game.players where room_id=p_room and not gone and last_seen>now()-interval '30 seconds')=4 then
      perform game.new_game(p_room);
    else perform game.to_lobby(p_room,'WAITING'); end if;
  else null; end case;
end $$;

create function game.to_lobby(p_room uuid, p_notice text) returns void language plpgsql set search_path='' as $$
begin
  delete from game.players where room_id=p_room and gone;
  update game.rooms set notice=p_notice, game_id=null where id=p_room;
  perform game.set_phase(p_room,'lobby',null);
end $$;

create function game.tick(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; h int; rd int;
begin
  select * into r from game.rooms where id=p_room;
  if not exists(select 1 from game.players where room_id=p_room and seat=r.host_seat and not gone and last_seen>now()-interval '30 seconds') then
    select seat into h from game.players where room_id=p_room and not gone and last_seen>now()-interval '30 seconds' order by joined_at limit 1;
    if h is not null then update game.rooms set host_seat=h where id=p_room; perform game.bump(p_room); end if;
  end if;
  if r.phase in ('card','ask','answer','reveal') then
    select round into rd from game.games where id=r.game_id;
    if (r.phase<>'reveal' or rd<3) and exists(select 1 from game.players where room_id=p_room and (gone or last_seen<now()-interval '60 seconds')) then
      update game.games set status='void' where id=r.game_id;
      update game.rooms set game_no=game_no-1 where id=p_room;
      perform game.to_lobby(p_room,'VOID'); return;
    end if;
  end if;
  if r.phase_ends is not null and r.phase_ends<=now() then perform game.next_phase(p_room); end if;
end $$;

-- 로그인한 사용자의 자리를 찾고, 방을 잠근 뒤 시간 경과를 반영한다
create function game.enter(p_code text) returns game.players language plpgsql set search_path='' as $$
declare rid uuid; p game.players;
begin
  select id into rid from game.rooms where code=upper(p_code) for update;
  if rid is null then return null; end if;
  update game.players set last_seen=now() where room_id=rid and uid=(select auth.uid()) and not gone;
  if not found then return null; end if;
  update game.rooms set last_active=now() where id=rid;
  perform game.tick(rid);
  select * into p from game.players where room_id=rid and uid=(select auth.uid());
  return p;
end $$;

create function game.phase_key(p_room uuid) returns text language sql stable set search_path='' as $$
  select concat_ws(':',r.game_no,r.phase,g.round,g.id) from game.rooms r left join game.games g on g.id=r.game_id where r.id=p_room $$;

create function game.state(p_room uuid, p_seat int) returns jsonb language plpgsql stable set search_path='' as $$
declare r game.rooms; g game.games; s game.secrets; known int[]; o jsonb; my game.turns; open boolean; cs game.cases;
begin
  select * into r from game.rooms where id=p_room;
  o:=jsonb_build_object('ok',true,'room',r.id,'code',r.code,'v',r.version,'phase',r.phase,'key',game.phase_key(p_room),
    'left',case when r.phase_ends is null then null else greatest(0,round(extract(epoch from r.phase_ends-now())*1000)) end,
    'me',p_seat,'host',r.host_seat,'gameNo',r.game_no,'total',r.total_games,'ready',to_jsonb(r.ready),'notice',r.notice,
    'players',(select jsonb_agg(jsonb_build_object('seat',seat,'nick',nick,'score',score,
       'online',not gone and last_seen>now()-interval '20 seconds') order by seat) from game.players where room_id=p_room));
  if r.game_id is null then return o; end if;
  select * into g from game.games where id=r.game_id;
  select * into cs from game.cases where id=g.case_id;
  select * into s from game.secrets where game_id=g.id;
  select facts into known from game.cards where game_id=g.id and seat=p_seat;
  open := r.phase not in ('ask','answer');
  o:=o||jsonb_build_object('round',g.round,'case',jsonb_build_object('title',cs.title,'intro',cs.intro,'facts',cs.facts),
    'card',jsonb_build_object('fake',p_seat=s.fake_seat,'known',(select jsonb_object_agg(x,s.truth[x+1]) from unnest(known) x)),
    'table',(select coalesce(jsonb_agg(jsonb_build_object('round',round,'asker',asker,'target',target,'fact',fact,'answer',answer) order by round,target),'[]')
       from game.turns where game_id=g.id and answer is not null and (round<g.round or (round=g.round and open))));
  if r.phase='ask' then
    select * into my from game.turns where game_id=g.id and round=g.round and asker=p_seat;
    o:=o||jsonb_build_object('ask',jsonb_build_object('target',my.target,'picked',my.fact,
      'asked',(select coalesce(jsonb_agg(fact),'[]') from game.turns where game_id=g.id and target=my.target and round<g.round),
      'full',(select coalesce(jsonb_agg(fact),'[]') from (select fact from game.turns where game_id=g.id and round=g.round and fact is not null group by fact having count(*)>1) q)));
  elsif r.phase='answer' then
    select * into my from game.turns where game_id=g.id and round=g.round and target=p_seat;
    o:=o||jsonb_build_object('answer',jsonb_build_object('asker',my.asker,'fact',my.fact,'picked',my.answer,
      'allowed',case when p_seat=s.fake_seat then '[0,1,2,3,4]'::jsonb when my.fact=any(known) then jsonb_build_array(s.truth[my.fact+1]) else '[4]'::jsonb end));
  elsif r.phase in ('vote','revote') then
    o:=o||jsonb_build_object('vote',jsonb_build_object('candidates',to_jsonb(g.candidates),
      'picked',(select target from game.votes where game_id=g.id and ballot=g.ballot and voter=p_seat)));
  elsif r.phase='last' then
    o:=o||jsonb_build_object('last',jsonb_build_object('fake',s.fake_seat,'target',s.last_target,
      'picked',case when p_seat=s.fake_seat then s.last_guess end));
  elsif r.phase in ('result','final') then o:=o||jsonb_build_object('result',g.result); end if;
  if r.phase in ('talk','vote','revote','last','result') then
    o:=o||jsonb_build_object('chat',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'seat',seat,'body',body) order by id),'[]')
      from (select * from game.chat where game_id=g.id order by id desc limit 40) c));
  end if;
  return o;
end $$;

create function game.reply(p game.players, p_error text default null) returns jsonb language sql stable set search_path='' as $$
  select game.state(p.room_id,p.seat)||case when p_error is null then '{}'::jsonb else jsonb_build_object('error',p_error) end $$;

create function game.clean_nick(p text) returns text language sql immutable set search_path='' as $$
  select left(trim(regexp_replace(coalesce(p,''),'[[:cntrl:][:space:]]+',' ','g')),8) $$;

-- 브라우저가 부를 수 있는 함수 ------------------------------------------
create function public.create_room(p_nick text) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=(select auth.uid()); n text:=game.clean_nick(p_nick); rid uuid; c text; a text:='ABCDEFGHJKMNPQRSTUVWXYZ23456789'; b bytea; i int;
begin
  if u is null then return jsonb_build_object('error','NO_AUTH'); end if;
  if n='' then return jsonb_build_object('error','NICK'); end if;
  if (select count(*) from game.rooms where created_by=u and created_at>now()-interval '1 hour')>=10 then return jsonb_build_object('error','TOO_MANY'); end if;
  c:=''; b:=uuid_send(gen_random_uuid())||uuid_send(gen_random_uuid());
  foreach i in array array[0,1,2,3,4,5,16,17,18,19,20,21] loop c:=c||substr(a,get_byte(b,i)%31+1,1); end loop;
  insert into game.rooms(code,created_by,host_seat) values(c,u,0) returning id into rid;
  insert into game.players(room_id,seat,uid,nick) values(rid,0,u,n);
  return game.state(rid,0);
end $$;

create function public.join_room(p_code text, p_nick text) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=(select auth.uid()); n text:=game.clean_nick(p_nick); r game.rooms; p game.players; st int;
begin
  if u is null then return jsonb_build_object('error','NO_AUTH'); end if;
  select * into r from game.rooms where code=upper(p_code) for update;
  if r.id is null then return jsonb_build_object('error','NO_ROOM'); end if;
  update game.players set gone=false,last_seen=now() where room_id=r.id and uid=u;
  if not found then
    if n='' then return jsonb_build_object('error','NICK'); end if;
    if r.phase<>'lobby' then return jsonb_build_object('error','PLAYING'); end if;
    delete from game.players where room_id=r.id and (gone or (last_seen<now()-interval '60 seconds'
      and (select count(*) from game.players where room_id=r.id)=4));
    if exists(select 1 from game.players where room_id=r.id and nick=n) then return jsonb_build_object('error','SAME_NICK'); end if;
    select min(x) into st from generate_series(0,3) x where not exists(select 1 from game.players where room_id=r.id and seat=x);
    if st is null then return jsonb_build_object('error','FULL'); end if;
    insert into game.players(room_id,seat,uid,nick) values(r.id,st,u,n);
  end if;
  perform game.bump(r.id);
  p:=game.enter(p_code);
  return game.reply(p);
end $$;

create function public.get_state(p_code text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code);
begin if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if; return game.reply(p); end $$;

create function public.start_game(p_code text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.host_seat<>p.seat then return game.reply(p,'NOT_HOST'); end if;
  if r.phase='final' then
    update game.players set score=0 where room_id=r.id; update game.rooms set game_no=0 where id=r.id;
    perform game.to_lobby(r.id,null); return game.reply(p);
  end if;
  if r.phase<>'lobby' then return game.reply(p,'LATE'); end if;
  if (select count(*) from game.players where room_id=r.id and not gone and last_seen>now()-interval '20 seconds')<4 then return game.reply(p,'NEED_FOUR'); end if;
  perform game.new_game(r.id);
  return game.reply(p);
end $$;

create function public.set_ready(p_code text, p_key text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  if p_key is distinct from game.phase_key(p.room_id) then return game.reply(p,'LATE'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase in ('card','talk','result') and not (p.seat=any(r.ready)) then
    update game.rooms set ready=ready||p.seat where id=r.id;
    if cardinality(r.ready)=3 then perform game.next_phase(r.id); else perform game.bump(r.id); end if;
  end if;
  return game.reply(p);
end $$;

create function public.ask_fact(p_code text, p_key text, p_fact int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; g game.games; t game.turns;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase<>'ask' or p_key is distinct from game.phase_key(r.id) then return game.reply(p,'LATE'); end if;
  select * into g from game.games where id=r.game_id;
  select * into t from game.turns where game_id=g.id and round=g.round and asker=p.seat;
  if t.fact is not null then return game.reply(p); end if;
  if p_fact is null or p_fact not between 0 and 5 then return game.reply(p,'BAD'); end if;
  if exists(select 1 from game.turns where game_id=g.id and target=t.target and fact=p_fact) then return game.reply(p,'ASKED'); end if;
  if (select count(*) from game.turns where game_id=g.id and round=g.round and fact=p_fact)>=2 then return game.reply(p,'FACT_FULL'); end if;
  update game.turns set fact=p_fact where game_id=g.id and round=g.round and asker=p.seat;
  if not exists(select 1 from game.turns where game_id=g.id and round=g.round and fact is null) then perform game.next_phase(r.id);
  else perform game.bump(r.id); end if;
  return game.reply(p);
end $$;

create function public.answer_fact(p_code text, p_key text, p_answer int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; g game.games; t game.turns; s game.secrets; ok int;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase<>'answer' or p_key is distinct from game.phase_key(r.id) then return game.reply(p,'LATE'); end if;
  if p_answer is null or p_answer not between 0 and 4 then return game.reply(p,'BAD'); end if;
  select * into g from game.games where id=r.game_id;
  select * into s from game.secrets where game_id=g.id;
  select * into t from game.turns where game_id=g.id and round=g.round and target=p.seat;
  if t.answer is not null then return game.reply(p); end if;
  if p.seat<>s.fake_seat then
    select case when t.fact=any(facts) then s.truth[t.fact+1] else 4 end into ok from game.cards where game_id=g.id and seat=p.seat;
    if p_answer<>ok then return game.reply(p,'NOT_ALLOWED'); end if;
  end if;
  update game.turns set answer=p_answer where game_id=g.id and round=g.round and target=p.seat;
  -- 누가 답했는지는 알리지 않는다. 모두 답해도 최소 10초는 채운다.
  if not exists(select 1 from game.turns where game_id=g.id and round=g.round and answer is null) then
    update game.rooms set phase_ends=greatest(phase_started+interval '10 seconds',now()) where id=r.id;
    perform game.bump(r.id);
    perform game.tick(r.id);
  end if;
  return game.reply(p);
end $$;

create function public.cast_vote(p_code text, p_key text, p_target int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; g game.games;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase not in ('vote','revote') or p_key is distinct from game.phase_key(r.id) then return game.reply(p,'LATE'); end if;
  select * into g from game.games where id=r.game_id;
  if p_target is null or p_target=p.seat or not (p_target=any(g.candidates)) then return game.reply(p,'BAD'); end if;
  insert into game.votes values(g.id,g.ballot,p.seat,p_target) on conflict do nothing;
  if (select count(*) from game.votes where game_id=g.id and ballot=g.ballot)=4 then perform game.next_phase(r.id); end if;
  return game.reply(p);
end $$;

create function public.last_guess(p_code text, p_key text, p_fact int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase<>'last' or p_key is distinct from game.phase_key(r.id) then return game.reply(p,'LATE'); end if;
  if p_fact is null or p_fact not between 0 and 5 then return game.reply(p,'BAD'); end if;
  update game.secrets set last_guess=p_fact where game_id=r.game_id and fake_seat=p.seat;
  if not found then return game.reply(p,'NOT_ALLOWED'); end if;
  perform game.next_phase(r.id);
  return game.reply(p);
end $$;

create function public.send_chat(p_code text, p_body text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; b text:=left(trim(regexp_replace(coalesce(p_body,''),'[[:cntrl:]]+',' ','g')),80);
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase<>'talk' then return game.reply(p,'LATE'); end if;
  if b='' then return game.reply(p); end if;
  if exists(select 1 from game.chat where game_id=r.game_id and seat=p.seat and at>now()-interval '1 second')
    or (select count(*) from game.chat where game_id=r.game_id and seat=p.seat)>=40 then return game.reply(p,'SLOW'); end if;
  insert into game.chat(game_id,seat,body) values(r.game_id,p.seat,b);
  perform game.bump(r.id);
  return game.reply(p);
end $$;

create function public.leave_room(p_code text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('ok',true); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase='lobby' then delete from game.players where room_id=r.id and seat=p.seat;
  else update game.players set gone=true where room_id=r.id and seat=p.seat; end if;
  if not exists(select 1 from game.players where room_id=r.id and not gone) then delete from game.rooms where id=r.id;
  else perform game.tick(r.id); perform game.bump(r.id); end if;
  return jsonb_build_object('ok',true);
end $$;

create function public.is_room_member(p_topic text) returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from game.players where 'room:'||room_id::text=p_topic and uid=(select auth.uid()) and not gone) $$;

revoke all on all functions in schema game from public, anon, authenticated;
revoke all on function public.create_room(text), public.join_room(text,text), public.get_state(text), public.start_game(text),
  public.set_ready(text,text), public.ask_fact(text,text,int), public.answer_fact(text,text,int), public.cast_vote(text,text,int),
  public.last_guess(text,text,int), public.send_chat(text,text), public.leave_room(text), public.is_room_member(text) from public, anon;
grant execute on function public.create_room(text), public.join_room(text,text), public.get_state(text), public.start_game(text),
  public.set_ready(text,text), public.ask_fact(text,text,int), public.answer_fact(text,text,int), public.cast_vote(text,text,int),
  public.last_guess(text,text,int), public.send_chat(text,text), public.leave_room(text), public.is_room_member(text) to authenticated;

-- 같은 방 사람만 신호를 받을 수 있다. 보내기 정책은 없으므로 브라우저의 직접 방송은 거부된다.
create policy "room members receive" on realtime.messages for select to authenticated
  using (extension='broadcast' and (select public.is_room_member((select realtime.topic()))));
