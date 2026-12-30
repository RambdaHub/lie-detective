-- 봇: 자기 카드와 공개된 답변만 보고 행동한다. 사람이 모두 고른 뒤에 움직인다.
alter table game.players add column is_bot boolean not null default false;
alter table game.cards add column hunch int;

create function game.humans(p_room uuid) returns int language sql stable set search_path='' as $$
  select count(*)::int from game.players where room_id=p_room and not is_bot and not gone $$;

-- 가장 의심스러운 사람과 그 이유. 진짜 봇도 단서를 4% 확률로 놓친다.
create function game.suspect(p_game uuid, p_seat int, p_cands int[], out target int, out reason text, out fact int)
language plpgsql set search_path='' as $$
#variable_conflict use_column
declare s game.secrets; known int[]; z int; t record; sc numeric; best numeric:=-9; why text; wf int; passes int; top int; w int; k text;
begin
  select * into s from game.secrets where game_id=p_game;
  select facts into known from game.cards where game_id=p_game and seat=p_seat;
  foreach z in array p_cands loop
    continue when z=p_seat;
    sc:=1+random()*0.3; why:='none'; wf:=null; passes:=0; top:=0;
    for t in select * from game.turns where game_id=p_game and target=z and answer is not null order by round loop
      w:=0; k:=null;
      if t.answer=4 then
        passes:=passes+1; sc:=sc+0.9; -- 진짜보다 가짜가 더 자주 하는 답
        if passes=2 then w:=100; k:='double';
        elsif p_seat<>s.fake_seat and not (t.fact=any(known)) then w:=100; k:='same';
        elsif p_seat<>s.fake_seat and exists(select 1 from game.turns o where o.game_id=p_game and o.fact=t.fact and o.answer=4 and o.target not in (z,p_seat)) then w:=40; k:='overlap'; end if;
      else -- 아직 공개되지 않은 사실에 답한 사람은 조금 더 믿는다
        sc:=sc+case when exists(select 1 from game.turns o where o.game_id=p_game and o.fact=t.fact and o.answer<4 and o.round<t.round) then 0.2 else -0.4 end;
      end if;
      if t.answer<4 and p_seat<>s.fake_seat then
        if t.fact=any(known) then if t.answer<>s.truth[t.fact+1] then w:=100; k:='wrong'; end if;
        elsif exists(select 1 from game.turns o where o.game_id=p_game and o.fact=t.fact and o.answer<4 and o.answer<>t.answer and o.target<>z) then w:=40; k:='conflict'; end if;
      end if;
      if w>0 and random()>0.04 then sc:=sc+w; if w>top then top:=w; why:=k; wf:=t.fact; end if; end if;
    end loop;
    if sc>best then best:=sc; target:=z; reason:=why; fact:=wf; end if;
  end loop;
end $$;

create function game.bots_act(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; g game.games; s game.secrets; t record; f int; a int; tgt int; seen int; passed boolean;
begin
  select * into r from game.rooms where id=p_room;
  select * into g from game.games where id=r.game_id;
  select * into s from game.secrets where game_id=g.id;
  if r.phase='ask' then
    for t in select u.*, c.facts from game.turns u join game.players p on p.room_id=p_room and p.seat=u.asker and p.is_bot
      join game.cards c on c.game_id=g.id and c.seat=u.asker where u.game_id=g.id and u.round=g.round and u.fact is null loop
      select x into f from generate_series(0,5) x
        where not exists(select 1 from game.turns o where o.game_id=g.id and o.target=t.target and o.fact=x)
          and (select count(*) from game.turns o where o.game_id=g.id and o.round=g.round and o.fact=x)<2
        order by ((x=any(t.facts))=(t.asker<>s.fake_seat)) desc, -- 진짜는 아는 것을, 가짜는 모르는 것을 묻는다
          exists(select 1 from game.turns o where o.game_id=g.id and o.fact=x and o.answer<4), random() limit 1;
      update game.turns set fact=f where game_id=g.id and round=g.round and asker=t.asker;
    end loop;
  elsif r.phase='answer' then
    -- 진짜 봇의 답은 정해져 있어 기본 채우기에 맡기고, 가짜 봇만 판단한다
    for t in select u.*, c.facts from game.turns u join game.players p on p.room_id=p_room and p.seat=u.target and p.is_bot
      join game.cards c on c.game_id=g.id and c.seat=u.target where u.game_id=g.id and u.round=g.round and u.answer is null and u.target=s.fake_seat loop
      select min(answer) into seen from game.turns where game_id=g.id and round<g.round and fact=t.fact and answer<4 and target<>t.target;
      passed:=exists(select 1 from game.turns where game_id=g.id and round<g.round and answer=4 and (target=t.target or fact=t.fact));
      a:=case when t.fact=any(t.facts) then s.truth[t.fact+1] when seen is not null then seen
        when not passed and random()<0.85 then 4 else floor(random()*4)::int end;
      update game.turns set answer=a where game_id=g.id and round=g.round and target=t.target;
    end loop;
  elsif r.phase in ('vote','revote') then
    for t in select p.seat, c.hunch from game.players p join game.cards c on c.game_id=g.id and c.seat=p.seat where p.room_id=p_room and p.is_bot loop
      tgt:=t.hunch;
      if tgt is null or not (tgt=any(g.candidates)) then select x.target into tgt from game.suspect(g.id,t.seat,g.candidates) x; end if;
      insert into game.votes values(g.id,g.ballot,t.seat,tgt) on conflict do nothing;
    end loop;
  elsif r.phase='last' and s.last_guess is null and exists(select 1 from game.players where room_id=p_room and seat=s.fake_seat and is_bot) then
    select x into f from generate_series(0,5) x left join game.turns u on u.game_id=g.id and u.target=s.last_target and u.fact=x
      where u.answer is null or u.answer=4
      order by coalesce(u.answer=4,false) desc,
        exists(select 1 from game.turns o where o.game_id=g.id and o.fact=x and o.answer=4 and o.target not in (s.fake_seat,s.last_target)), random() limit 1;
    update game.secrets set last_guess=f where game_id=g.id;
  end if;
end $$;

create function game.bots_talk(p_room uuid) returns void language plpgsql set search_path='' as $$
declare g uuid; fake int; h record; msg text; n text; lab text; i int; cs jsonb; seats int[]; tg int[]; why text[]; fc int[]; z int;
begin
  select r.game_id, s.fake_seat, c.facts into g, fake, cs from game.rooms r join game.secrets s on s.game_id=r.game_id
    join game.games m on m.id=r.game_id join game.cases c on c.id=m.case_id where r.id=p_room;
  select array_agg(seat order by random()) into seats from game.players where room_id=p_room and is_bot;
  if seats is null then return; end if;
  for i in 1..cardinality(seats) loop
    select * into h from game.suspect(g,seats[i],'{0,1,2,3}');
    tg[i]:=h.target; why[i]:=h.reason; fc[i]:=h.fact;
    if seats[i]=fake and why[i]='none' and random()<0.2 then -- 가짜 봇의 허풍
      select u.fact into z from game.turns u where u.game_id=g and u.target=tg[i] and u.answer<4 order by random() limit 1;
      if z is not null then why[i]:='wrong'; fc[i]:=z; end if;
    end if;
  end loop;
  -- 확신이 없는 진짜 봇은 다른 봇의 확실한 주장을 참고한다 (허풍에 속을 수도 있다)
  for i in 1..cardinality(seats) loop
    if seats[i]<>fake and why[i] in ('none','overlap','conflict') and random()<0.9 then
      select tg[j] into z from generate_subscripts(tg,1) j where j<>i and why[j] in ('wrong','same','double') and tg[j]<>seats[i]
        group by tg[j] order by count(*) desc, random() limit 1;
      if z is not null then tg[i]:=z; why[i]:='agree'; end if;
    end if;
  end loop;
  for i in 1..cardinality(seats) loop
    update game.cards set hunch=tg[i] where game_id=g and seat=seats[i];
    select nick into n from game.players where room_id=p_room and seat=tg[i];
    lab:=cs->fc[i]->>'label';
    msg:=case why[i]
      when 'wrong' then n||' 님의 “'||lab||'” 답이 제가 본 것과 달라요.'
      when 'same' then n||' 님과 제가 못 본 사실이 겹쳐요.'
      when 'double' then n||' 님이 “못 봤어요”를 두 번 했어요.'
      when 'overlap' then '“'||lab||'” 질문에 두 명이 못 봤다고 했어요. '||n||' 님이 의심돼요.'
      when 'conflict' then '“'||lab||'” 답이 서로 달라요. '||n||' 님이 의심돼요.'
      when 'agree' then '저도 '||n||' 님이 의심돼요.'
      else (array['확실한 모순은 못 찾았어요. 굳이 고르면 '||n||' 님이요.', n||' 님이 조금 마음에 걸려요.', '저는 잘 모르겠어요. '||n||' 님은 어떻게 생각하세요?'])[1+floor(random()*3)::int] end;
    insert into game.chat(game_id,seat,body,at) values(g,seats[i],left(msg,80),now()+make_interval(secs=>case when why[i]='agree' then 8+i*2 else i*3 end));
  end loop;
end $$;

-- 사람이 모두 마쳤으면 다음으로
create function game.try_advance(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; g game.games; n int:=game.humans(p_room); left_ int;
begin
  select * into r from game.rooms where id=p_room;
  select * into g from game.games where id=r.game_id;
  if r.phase='ask' then
    select count(*) into left_ from game.turns u join game.players p on p.room_id=p_room and p.seat=u.asker and not p.is_bot where u.game_id=g.id and u.round=g.round and u.fact is null;
    if left_=0 then perform game.next_phase(p_room); else perform game.bump(p_room); end if;
  elsif r.phase='answer' then
    select count(*) into left_ from game.turns u join game.players p on p.room_id=p_room and p.seat=u.target and not p.is_bot where u.game_id=g.id and u.round=g.round and u.answer is null;
    -- 누가 답했는지는 알리지 않는다. 사람이 둘 이상이면 모두 답해도 최소 10초를 채운다.
    if left_=0 then
      update game.rooms set phase_ends=greatest(phase_started+case when n>1 then interval '10 seconds' else interval '2 seconds' end,now()) where id=p_room;
      perform game.bump(p_room); perform game.tick(p_room);
    end if;
  elsif r.phase in ('vote','revote') then
    select count(*) into left_ from game.players p where p.room_id=p_room and not p.is_bot and not exists(select 1 from game.votes v where v.game_id=g.id and v.ballot=g.ballot and v.voter=p.seat);
    if left_=0 then perform game.next_phase(p_room); end if;
  elsif r.phase in ('card','talk','result') then
    if cardinality(r.ready)>=n then perform game.next_phase(p_room); else perform game.bump(p_room); end if;
  end if;
end $$;

create or replace function game.next_phase(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; g game.games; s game.secrets; t record; f int;
begin
  perform game.bots_act(p_room);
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
    else perform game.bots_talk(p_room); perform game.set_phase(p_room,'talk',90); end if;
  when 'talk' then perform game.set_phase(p_room,'vote',20);
  when 'vote','revote' then
    perform game.tally(p_room);
    -- 봇이 붙잡히면 기다리는 시간을 줄인다
    update game.rooms set phase_ends=now()+interval '5 seconds' where id=p_room and phase='last'
      and exists(select 1 from game.players where room_id=p_room and seat=s.fake_seat and is_bot);
  when 'last' then perform game.finish(p_room);
  when 'result' then
    if r.game_no>=r.total_games then perform game.set_phase(p_room,'final',null);
    elsif (select count(*) from game.players where room_id=p_room and (is_bot or (not gone and last_seen>now()-interval '30 seconds')))=4 then
      perform game.new_game(p_room);
    else perform game.to_lobby(p_room,'WAITING'); end if;
  else null; end case;
end $$;

create or replace function game.tick(p_room uuid) returns void language plpgsql set search_path='' as $$
declare r game.rooms; h int; rd int;
begin
  select * into r from game.rooms where id=p_room;
  if not exists(select 1 from game.players where room_id=p_room and seat=r.host_seat and not is_bot and not gone and last_seen>now()-interval '30 seconds') then
    select seat into h from game.players where room_id=p_room and not is_bot and not gone and last_seen>now()-interval '30 seconds' order by joined_at limit 1;
    if h is not null then update game.rooms set host_seat=h where id=p_room; perform game.bump(p_room); end if;
  end if;
  if r.phase in ('card','ask','answer','reveal') then
    select round into rd from game.games where id=r.game_id;
    if (r.phase<>'reveal' or rd<3) and exists(select 1 from game.players where room_id=p_room and not is_bot and (gone or last_seen<now()-interval '60 seconds')) then
      update game.games set status='void' where id=r.game_id;
      update game.rooms set game_no=game_no-1 where id=p_room;
      perform game.to_lobby(p_room,'VOID'); return;
    end if;
  end if;
  if r.phase_ends is not null and r.phase_ends<=now() then perform game.next_phase(p_room); end if;
end $$;

-- 상태에 봇 표시와 필요한 준비 인원을 더하고, 아직 시각이 안 된 봇의 말은 숨긴다
alter function game.state(uuid,int) rename to state_base;
create function game.state(p_room uuid, p_seat int) returns jsonb language plpgsql stable set search_path='' as $$
declare o jsonb:=game.state_base(p_room,p_seat); g uuid;
begin
  o:=o||jsonb_build_object('need',game.humans(p_room),'players',(select jsonb_agg(jsonb_build_object('seat',seat,'nick',nick,'score',score,'bot',is_bot,
    'online',is_bot or (not gone and last_seen>now()-interval '20 seconds')) order by seat) from game.players where room_id=p_room));
  if o ? 'chat' then
    select game_id into g from game.rooms where id=p_room;
    o:=o||jsonb_build_object('chat',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'seat',seat,'body',body) order by at,id),'[]')
      from (select * from game.chat where game_id=g and at<=now() order by at desc,id desc limit 40) c));
  end if;
  return o;
end $$;

create or replace function public.join_room(p_code text, p_nick text) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=(select auth.uid()); n text:=game.clean_nick(p_nick); r game.rooms; p game.players; st int;
begin
  if u is null then return jsonb_build_object('error','NO_AUTH'); end if;
  select * into r from game.rooms where code=upper(p_code) for update;
  if r.id is null then return jsonb_build_object('error','NO_ROOM'); end if;
  update game.players set gone=false,last_seen=now() where room_id=r.id and uid=u;
  if not found then
    if n='' then return jsonb_build_object('error','NICK'); end if;
    if r.phase<>'lobby' then return jsonb_build_object('error','PLAYING'); end if;
    if exists(select 1 from game.players where room_id=r.id and nick=n) then return jsonb_build_object('error','SAME_NICK'); end if;
    delete from game.players where room_id=r.id and gone;
    if (select count(*) from game.players where room_id=r.id)=4 then -- 가득 차면 봇, 오래 끊긴 사람 순으로 자리를 내준다
      delete from game.players where room_id=r.id and seat=(select seat from game.players where room_id=r.id
        and (is_bot or last_seen<now()-interval '60 seconds') order by is_bot desc, seat desc limit 1);
    end if;
    select min(x) into st from generate_series(0,3) x where not exists(select 1 from game.players where room_id=r.id and seat=x);
    if st is null then return jsonb_build_object('error','FULL'); end if;
    insert into game.players(room_id,seat,uid,nick) values(r.id,st,u,n);
  end if;
  perform game.bump(r.id);
  p:=game.enter(p_code);
  return game.reply(p);
end $$;

-- p_seat 이 없으면 빈자리를 모두 채우고, 있으면 그 자리의 봇을 뺀다
create function public.set_bots(p_code text, p_seat int default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; st int; n text;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.host_seat<>p.seat then return game.reply(p,'NOT_HOST'); end if;
  if r.phase<>'lobby' then return game.reply(p,'LATE'); end if;
  if p_seat is not null then delete from game.players where room_id=r.id and seat=p_seat and is_bot;
  else
    for st in select x from generate_series(0,3) x where not exists(select 1 from game.players where room_id=r.id and seat=x) loop
      select '봇 '||b into n from unnest(array['돋보기','수첩','발자국','손전등','나침반']) b
        where not exists(select 1 from game.players where room_id=r.id and nick='봇 '||b) order by random() limit 1;
      insert into game.players(room_id,seat,uid,nick,is_bot) values(r.id,st,gen_random_uuid(),n,true);
    end loop;
  end if;
  perform game.bump(r.id);
  return game.reply(p);
end $$;

create or replace function public.start_game(p_code text) returns jsonb language plpgsql security definer set search_path='' as $$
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
  if (select count(*) from game.players where room_id=r.id and (is_bot or (not gone and last_seen>now()-interval '20 seconds')))<4 then return game.reply(p,'NEED_FOUR'); end if;
  perform game.new_game(r.id);
  return game.reply(p);
end $$;

create or replace function public.set_ready(p_code text, p_key text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  if p_key is distinct from game.phase_key(p.room_id) then return game.reply(p,'LATE'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase in ('card','talk','result') and not (p.seat=any(r.ready)) then
    update game.rooms set ready=ready||p.seat where id=r.id;
    perform game.try_advance(r.id);
  end if;
  return game.reply(p);
end $$;

create or replace function public.ask_fact(p_code text, p_key text, p_fact int) returns jsonb language plpgsql security definer set search_path='' as $$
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
  perform game.try_advance(r.id);
  return game.reply(p);
end $$;

create or replace function public.answer_fact(p_code text, p_key text, p_answer int) returns jsonb language plpgsql security definer set search_path='' as $$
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
  perform game.try_advance(r.id);
  return game.reply(p);
end $$;

create or replace function public.cast_vote(p_code text, p_key text, p_target int) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms; g game.games;
begin
  if p.room_id is null then return jsonb_build_object('error','NOT_MEMBER'); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase not in ('vote','revote') or p_key is distinct from game.phase_key(r.id) then return game.reply(p,'LATE'); end if;
  select * into g from game.games where id=r.game_id;
  if p_target is null or p_target=p.seat or not (p_target=any(g.candidates)) then return game.reply(p,'BAD'); end if;
  insert into game.votes values(g.id,g.ballot,p.seat,p_target) on conflict do nothing;
  perform game.try_advance(r.id);
  return game.reply(p);
end $$;

create or replace function public.leave_room(p_code text) returns jsonb language plpgsql security definer set search_path='' as $$
declare p game.players:=game.enter(p_code); r game.rooms;
begin
  if p.room_id is null then return jsonb_build_object('ok',true); end if;
  select * into r from game.rooms where id=p.room_id;
  if r.phase='lobby' then delete from game.players where room_id=r.id and seat=p.seat;
  else update game.players set gone=true where room_id=r.id and seat=p.seat; end if;
  if game.humans(r.id)=0 then delete from game.rooms where id=r.id;
  else perform game.tick(r.id); perform game.bump(r.id); end if;
  return jsonb_build_object('ok',true);
end $$;

revoke all on all functions in schema game from public, anon, authenticated;
revoke all on function public.set_bots(text,int) from public, anon;
grant execute on function public.set_bots(text,int) to authenticated;
