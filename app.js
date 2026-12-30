(() => {
'use strict';
const $ = s => document.querySelector(s), main = $('#main'), dock = $('#dock'), sheet = $('#sheet');
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
// ?p=1~4 는 한 기기에서 여러 명을 시험할 때 로그인을 나누는 용도
const slot = (new URLSearchParams(location.search).get('p') || '').replace(/\D/g, '').slice(0, 1);
const sb = supabase.createClient(GAME_CONFIG.url, GAME_CONFIG.key, {auth: {storageKey: 'lie-detective' + slot, detectSessionInUrl: false}});
const store = {get(k){try{return localStorage.getItem('ld' + slot + k) || ''}catch{return ''}}, set(k, v){try{localStorage.setItem('ld' + slot + k, v)}catch{}}};
const PASS = 4, NAMES = {lobby:'대기실', card:'내 목격 카드', ask:'질문 고르기', answer:'답하기', reveal:'답변 공개', talk:'토론', vote:'투표', revote:'재투표', last:'마지막 기회', result:'사건 결과', final:'최종 결과'};
const SECS = {card:15, ask:15, answer:20, reveal:5, talk:90, vote:20, revote:15, last:15, result:45};
const ERR = {NO_AUTH:'로그인이 끊겼어요. 새로고침해 주세요.', NICK:'닉네임을 입력해 주세요.', NO_ROOM:'없는 방이에요. 링크를 다시 확인해 주세요.', PLAYING:'게임이 진행 중이에요. 대기실로 돌아오면 들어갈 수 있어요.', FULL:'네 명이 모두 찬 방이에요.', SAME_NICK:'같은 닉네임이 있어요. 다른 이름을 써 주세요.', TOO_MANY:'방을 너무 많이 만들었어요. 잠시 뒤 다시 해 주세요.', NOT_HOST:'방장만 시작할 수 있어요.', NEED_FOUR:'네 명이 모두 접속해야 시작할 수 있어요.', LATE:'이미 다음 단계로 넘어갔어요.', FACT_FULL:'두 명이 먼저 골랐어요. 다른 사실을 골라 주세요.', ASKED:'이 사람에게 이미 물어본 사실이에요.', NOT_ALLOWED:'선택할 수 없는 답이에요.', BAD:'선택할 수 없어요.', SLOW:'조금 천천히 보내 주세요.'};
let S = null, code = '', deadline = 0, sel = null, selKey = '', busy = false, channel = null, view = '', seq = 0, applied = 0, autoSent = '', holding = false, offline = false;

const toast = m => { const t = $('#toast'); t.textContent = m; t.classList.add('on'); clearTimeout(toast.t); toast.t = setTimeout(() => t.classList.remove('on'), 2600); };
const nick = seat => esc(S.players.find(p => p.seat === seat)?.nick || '나간 사람');
const fact = f => S.case.facts[f];
const ansText = (f, a) => a === PASS ? '못 봤어요' : fact(f).options[a];

async function call(fn, args = {}, quiet) {
  const n = ++seq;
  let data, error;
  try { ({data, error} = await sb.rpc(fn, args)); } catch (e) { error = e; }
  if (error) {
    if (!offline) { offline = true; toast('연결이 불안정해요. 다시 연결하는 중이에요.'); }
    return null;
  }
  offline = false;
  if (data?.error && !quiet) toast(ERR[data.error] || '처리하지 못했어요. 다시 해 주세요.');
  if (data?.ok && data.phase && n > applied) { applied = n; apply(data); }
  return data;
}
async function act(fn, args) {
  if (busy) return; busy = true; lockDock();
  try { return await call(fn, {p_code: code, ...args}); } finally { busy = false; view = ''; if (S) render(); }
}
function lockDock() { dock.querySelectorAll('button:not(.hold)').forEach(b => b.disabled = true); }

function apply(s) {
  if (S && S.room === s.room && s.v < S.v) return;
  S = s; code = s.code; deadline = s.left == null ? 0 : performance.now() + s.left;
  if (selKey !== s.key) { sel = null; selKey = s.key; }
  if (location.hash.slice(1) !== code) history.replaceState(null, '', location.pathname + location.search + '#' + code);
  listen(); render();
}
function listen() {
  const topic = 'room:' + S.room;
  if (channel?.key === topic) return;
  if (channel) sb.removeChannel(channel.ch);
  const ch = sb.channel(topic, {config: {private: true}});
  channel = {key: topic, ch};
  ch.on('broadcast', {event: 'changed'}, m => { if ((m.payload?.v ?? Infinity) > S.v) call('get_state', {p_code: code}, true); });
  sb.realtime.setAuth().then(() => ch.subscribe());
}

// ---------- 소리: 파일 없이 만들어 낸다. 역할을 드러내는 소리는 결과 전에 내지 않는다 ----------
const Sound = (() => {
  let ac, off = store.get('mute') === '1';
  const btn = $('#mute'), label = () => { btn.textContent = off ? '소리 꺼짐' : '소리 켜짐'; btn.setAttribute('aria-pressed', String(!off)); };
  const ready = () => { if (off) return null; try { ac ||= new (window.AudioContext || window.webkitAudioContext)(); if (ac.state === 'suspended') ac.resume(); return ac.state === 'closed' ? null : ac; } catch { return null; } };
  addEventListener('pointerdown', ready, {passive: true}); label();
  function tone(freq, at, len, vol = .12, type = 'triangle', to) {
    const c = ready(); if (!c || c.state !== 'running') return; const o = c.createOscillator(), g = c.createGain(), t = c.currentTime + at;
    o.type = type; o.frequency.setValueAtTime(freq, t); if (to) o.frequency.exponentialRampToValueAtTime(to, t + len);
    g.gain.setValueAtTime(.0001, t); g.gain.exponentialRampToValueAtTime(vol, t + .008); g.gain.exponentialRampToValueAtTime(.0001, t + len); o.connect(g).connect(c.destination); o.start(t); o.stop(t + len + .02);
  }
  function rustle(at, len, vol = .08, hz = 2600) {
    const c = ready(); if (!c || c.state !== 'running') return; const b = c.createBuffer(1, Math.ceil(c.sampleRate * len), c.sampleRate), d = b.getChannelData(0);
    for (let i = 0; i < d.length; i++) d[i] = (Math.random() * 2 - 1) * (1 - i / d.length) ** 2;
    const s = c.createBufferSource(), f = c.createBiquadFilter(), g = c.createGain(); s.buffer = b; f.type = 'bandpass'; f.frequency.value = hz; f.Q.value = .7; g.gain.value = vol; s.connect(f).connect(g).connect(c.destination); s.start(c.currentTime + at);
  }
  const stamp = at => { tone(150, at, .22, .4, 'sine', 48); rustle(at, .07, .35, 700); };
  return {
    toggle() { off = !off; store.set('mute', off ? '1' : ''); label(); if (!off) { ready(); setTimeout(() => tone(660, 0, .1), 60); } },
    pick() { tone(520, 0, .05, .06); }, tick() { tone(1150, 0, .035, .05, 'square'); },
    phase(s) {
      if (s.phase === 'card') { rustle(0, .25, .2); rustle(.18, .2, .15); }
      else if (s.phase === 'ask' || s.phase === 'answer') tone(440, 0, .09, .08);
      else if (s.phase === 'reveal') [0, .13, .26, .39].forEach(t => rustle(t, .1, .22, 3200));
      else if (s.phase === 'talk') { tone(392, 0, .16); tone(523, .14, .24); }
      else if (s.phase === 'vote' || s.phase === 'revote') { tone(294, 0, .2, .14); tone(294, .26, .3, .14); }
      else if (s.phase === 'last') stamp(.1);
      else if (s.phase === 'result') { if (!s.result.caught) stamp(.1); const won = s.result.points[s.me] > 0; (won ? [523, 659, 784] : [392, 330, 262]).forEach((f, i) => tone(f, .45 + i * .15, .28, .12)); }
      else if (s.phase === 'final') [523, 659, 784, 1047].forEach((f, i) => tone(f, i * .14, .4, .13));
    }
  };
})();

// ---------- 화면 ----------
const caseCard = () => `<section class="paper case"><p class="small quiet">사건 개요</p><h2>${esc(S.case.title)}</h2><p>${esc(S.case.intro)}</p></section>`;
const opt = (v, text, {off, note} = {}) => `<button class="opt" data-pick="${v}" aria-pressed="${sel === v}" ${off ? 'disabled' : ''}>${esc(text)}${note ? `<em>${esc(note)}</em>` : ''}</button>`;
function grid(clues = [], only) {
  const cell = (f, seat) => {
    const t = S.table.find(t => t.fact === f && t.target === seat);
    if (!t) return '<td class="none" aria-label="질문 없음">·</td>';
    const c = clues.some(c => c.fact === f) && seat === S.result?.fake;
    return `<td class="${t.answer === PASS ? 'pass' : ''} ${c || (only && t.round === only) ? 'clue' : ''}">${c ? '! ' : ''}${esc(ansText(f, t.answer))}<small>${t.round}라운드</small></td>`;
  };
  const seats = [0, 1, 2, 3];
  return `<div class="scroll"><table><caption class="small" hidden>사람별 답변 기록</caption><thead><tr><th scope="col">사실</th>${seats.map(s => `<th scope="col">${nick(s)}${s === S.me ? '<br>(나)' : ''}</th>`).join('')}</tr></thead><tbody>${S.case.facts.map((x, f) => `<tr><th scope="row">${esc(x.label)}</th>${seats.map(s => cell(f, s)).join('')}</tr>`).join('')}</tbody></table></div>`;
}
const waiting = t => `<section class="paper"><p class="say">${t}</p><p class="quiet">모두의 차례가 끝나면 넘어갑니다.</p></section>`;
const scores = d => `<ul class="score">${[...S.players].sort((a, b) => b.score - a.score).map(p => `<li><span>${esc(p.nick)}${p.seat === S.me ? ' (나)' : ''}</span><span class="quiet">${d ? '+' + d[p.seat] : ''}</span><b>${p.score}점</b></li>`).join('')}</ul>`;
function clueText(c) {
  const l = esc(fact(c.fact).label);
  if (c.type === 'wrong') return `${c.round}라운드 ${l} 질문에 “${esc(ansText(c.fact, c.answer))}”라고 답했지만 정답은 “${esc(fact(c.fact).options[S.result.truth[c.fact]])}”였어요.`;
  if (c.type === 'double_pass') return `${c.round}라운드 ${l} 질문에서 “못 봤어요”를 두 번째로 말했어요. 진짜는 한 번만 할 수 있어요.`;
  return `${c.round}라운드 ${l} 질문에 “못 봤어요”라고 했지만, 그 사실을 못 본 진짜는 ${nick(c.seat)} 님이었어요.`;
}

const screens = {
  lobby() {
    const n = S.players.length, host = S.me === S.host;
    const note = {VOID: '연결이 60초 넘게 끊겨 이번 판은 무효예요. 점수는 그대로예요.', WAITING: '네 명이 다시 모이면 이어서 할 수 있어요.'}[S.notice];
    return [`${note ? `<section class="paper"><p>${note}</p></section>` : ''}<h1 class="serif">목격자 ${n}명 도착</h1>
      <ul class="seats">${[0, 1, 2, 3].map(i => { const p = S.players.find(p => p.seat === i); return p ? `<li><b>${esc(p.nick)}</b><span class="small quiet">${[p.seat === S.me && '나', p.seat === S.host && '방장', p.bot ? '컴퓨터' : p.online ? '접속 중' : '연결 끊김', S.gameNo > 0 && p.score + '점'].filter(Boolean).join(' · ')}</span>${p.bot && host ? `<button class="tiny" data-act="unbot" data-seat="${p.seat}" aria-label="${esc(p.nick)} 빼기">빼기</button>` : ''}</li>` : '<li class="empty">빈자리</li>'; }).join('')}</ul>
      ${host && n < 4 ? `<button class="sub" data-act="bots">빈자리 ${4 - n}개 봇으로 채우기</button>` : ''}${S.players.some(p => p.bot) && S.need < 4 ? '<p class="small quiet">친구가 링크로 들어오면 봇이 자리를 비켜 줘요. 봇도 자기 카드와 공개된 답만 봐요.</p>' : ''}
      <section class="paper"><ol class="rules"><li>네 명 중 한 명은 가짜 목격자입니다.</li><li>진짜는 사실 6개 중 5개, 가짜는 3개를 압니다.</li><li>세 번 묻고 답한 뒤, 모순을 찾아 가짜에게 투표하세요.</li><li>한 사람이 “못 봤어요”를 두 번 하면 가짜입니다.</li></ol><p class="small quiet" style="margin-top:10px">내 화면은 보여 주지 말고, 질문하는 동안에는 답을 말하지 마세요.</p></section>
      <button class="sub" data-act="leave">방 나가기</button>`,
      `<button class="sub" data-act="share">초대 링크 보내기</button>` + (host ? `<button class="main" data-act="start" ${S.players.filter(p => p.online).length < 4 ? 'disabled' : ''}>${n < 4 ? `${4 - n}명 더 필요` : S.gameNo ? '이어서 시작' : '게임 시작'}</button>` : '<button class="main" disabled>방장이 시작해요</button>')];
  },
  card() { return [caseCard() + `<p>아래 버튼을 누르고 있는 동안만 내 역할과 본 사실이 보여요. 옆 사람이 보지 않게 확인하세요.</p>`, ready('확인했어요')]; },
  ask() {
    const a = S.ask;
    if (a.picked != null) return [waiting(`${nick(a.target)} 님에게 ${esc(fact(a.picked).label)}에 대해 물었어요.`)];
    return [`<p class="say">${nick(a.target)} 님에게 무엇을 물을까요?</p><div class="opts two">${S.case.facts.map((x, f) => { const asked = a.asked.includes(f), full = a.full.includes(f); if ((asked || full) && sel === f) { sel = null; toast(ERR.FACT_FULL); } return opt(f, x.label, {off: asked || full, note: asked ? '이미 물음' : full ? '마감' : ''}); }).join('')}</div>${S.table.length ? `<section class="paper">${grid()}</section>` : ''}`,
      `<button class="main" data-act="ask" ${sel == null ? 'disabled' : ''}>질문하기</button>`];
  },
  answer() {
    const a = S.answer;
    if (a.picked != null) return [waiting('답변을 제출했어요.')];
    return [`<section><p class="quiet">${nick(a.asker)} 님의 질문</p><p class="say">${esc(fact(a.fact).q)}</p></section><div class="opts">${fact(a.fact).options.map((o, i) => opt(i, o, {off: !a.allowed.includes(i), note: a.allowed.includes(i) ? '' : '선택 불가'})).join('')}${opt(PASS, '못 봤어요', {off: !a.allowed.includes(PASS), note: a.allowed.includes(PASS) ? '' : '선택 불가'})}</div>`,
      `<button class="main" data-act="answer" ${sel == null ? 'disabled' : ''}>이렇게 답하기</button>`];
  },
  reveal() { return [`<section class="paper">${grid([], S.round)}</section><p class="quiet">굵은 테두리가 이번 라운드 답변이에요.</p>`]; },
  talk() { return [`<section class="paper">${grid()}</section>`, ready('투표로')]; },
  vote() {
    const v = S.vote;
    if (v.picked != null) return [`<section class="paper">${grid()}</section>` + waiting(`${nick(v.picked)} 님에게 투표했어요.`)];
    return [`<p class="say">${S.phase === 'revote' ? '동점이에요. 다시 골라 주세요.' : '가짜 목격자는 누구일까요?'}</p><div class="opts">${v.candidates.filter(s => s !== S.me).map(s => opt(s, S.players.find(p => p.seat === s)?.nick)).join('')}</div><section class="paper">${grid()}</section>`,
      `<button class="main" data-act="vote" ${sel == null ? 'disabled' : ''}>투표하기</button>`];
  },
  last() {
    const l = S.last, mine = l.fake === S.me;
    return [`<span class="stamp">가짜 검거</span><p class="say">${mine ? `마지막 기회예요. ${nick(l.target)} 님이 못 본 사실은 무엇일까요?` : `${nick(l.fake)} 님이 가짜였어요. ${nick(l.target)} 님이 못 본 사실을 맞히면 1점을 얻어요.`}</p>${mine ? `<div class="opts two">${S.case.facts.map((x, f) => opt(f, x.label)).join('')}</div>` : ''}<section class="paper">${grid()}</section>`,
      mine ? `<button class="main" data-act="last" ${sel == null ? 'disabled' : ''}>이 사실이에요</button>` : ''];
  },
  result() {
    const r = S.result, fk = nick(r.fake);
    return [`<span class="stamp">${r.caught ? '가짜 검거' : '가짜 탈출'}</span><p class="say">${r.fake === S.me ? '당신이 가짜였어요.' : `가짜는 ${fk} 님이었어요.`}</p>${r.accused == null ? '<p class="quiet">재투표도 동점이라 아무도 지목되지 않았어요.</p>' : r.caught ? '' : `<p class="quiet">${nick(r.accused)} 님이 잘못 지목됐어요.</p>`}
      ${r.caught ? `<p>${r.lastGuess == null ? '마지막 기회는 시간이 지나 놓쳤어요.' : r.bonus ? '마지막 기회를 맞혀 가짜가 1점을 얻었어요.' : '마지막 기회는 맞히지 못했어요.'}</p>` : ''}
      <section class="paper"><h3>${r.caught ? '어디서 들켰을까?' : '놓친 단서'}</h3><ul class="clues" style="margin-top:10px">${r.clues.length ? r.clues.slice(0, 3).map(c => `<li>${clueText(c)}</li>`).join('') : '<p>끝까지 허점이 없었어요.</p>'}</ul></section>
      <section class="paper">${grid(r.clues)}</section>
      <section class="paper"><h3>사건의 진실</h3><p>${S.case.facts.map((x, f) => `${esc(x.label)} <b>${esc(x.options[r.truth[f]])}</b>`).join(' · ')}</p></section>${scores(r.points)}`, ready(S.gameNo >= S.total ? '최종 결과' : '다음 사건')];
  },
  final() {
    const top = Math.max(...S.players.map(p => p.score)), w = S.players.filter(p => p.score === top).map(p => esc(p.nick)).join(', ');
    return [`<span class="stamp">수사 종결</span><h1 class="serif">${w} 님 우승</h1>${scores()}<button class="sub" data-act="leave">방 나가기</button>`, S.me === S.host ? '<button class="main" data-act="start">대기실로 돌아가기</button>' : '<button class="main" disabled>방장을 기다리는 중</button>'];
  }
};
screens.revote = screens.vote;
function ready(label) { const on = S.ready.includes(S.me); return `<button class="main" data-act="ready" ${on ? 'disabled' : ''}>${on ? '대기 중' : label} ${S.ready.length}/${S.need}</button>`; }

function render() {
  const [html, foot = ''] = screens[S.phase](), hold = S.card && !['last', 'result', 'final'].includes(S.phase);
  $('#top').hidden = false;
  $('#fileNo').textContent = S.gameNo ? `${S.gameNo}/${S.total}번째 사건${S.round && !['card', 'result', 'final', 'lobby'].includes(S.phase) ? ` · ${S.round}라운드` : ''}` : '거짓말 탐정';
  $('#phaseName').textContent = NAMES[S.phase];
  const sig = html + foot + hold;
  if (sig !== view) {
    const newPhase = main.dataset.key !== S.key, f = document.activeElement, back = f && (main.contains(f) || dock.contains(f)) && (f.dataset.pick != null ? `[data-pick="${f.dataset.pick}"]` : f.dataset.act && `[data-act="${f.dataset.act}"]`);
    view = sig; main.innerHTML = html; main.dataset.key = S.key; main.classList.toggle('enter', newPhase); if (newPhase) Sound.phase(S);
    if (!dock.querySelector('.hold') || !hold) { if (holding) hide(); dock.innerHTML = hold ? '<button class="hold" id="hold" aria-describedby="phaseName">누르고 내 카드 보기</button>' : ''; }
    dock.querySelectorAll(':scope>:not(.hold)').forEach(e => e.remove());
    dock.insertAdjacentHTML('beforeend', foot); dock.hidden = !hold && !foot;
    if (newPhase) scrollTo(0, 0); else if (back) document.querySelector(back)?.focus({preventScroll: true});
    if (busy) lockDock();
  }
  const talk = S.phase === 'talk'; $('#chat').hidden = !talk;
  if (talk) { const log = $('#log'), h = S.chat.map(c => `<div><b>${nick(c.seat)}</b> ${esc(c.body)}</div>`).join(''); if (log.innerHTML !== h) { log.innerHTML = h; log.scrollTop = log.scrollHeight; } }
  if (holding) show();
  clock();
}
function clock() {
  const c = $('#clock'), left = deadline ? Math.max(0, deadline - performance.now()) : 0;
  c.hidden = $('#bar').hidden = !deadline; if (!deadline || !S) return;
  const s = Math.ceil(left / 1000); if (c.textContent !== String(s)) { c.textContent = s; if (s > 0 && s <= 5 && ['ask', 'answer', 'vote', 'revote', 'last'].includes(S.phase) && sel == null && !((S.ask || S.answer || S.vote || {}).picked ?? null) !== null) Sound.tick(); }
  c.classList.toggle('hurry', s <= 5); $('#bar i').style.transform = `scaleX(${Math.min(1, left / 1000 / SECS[S.phase])})`;
  if (left < 1200 && sel != null && !busy && autoSent !== S.key) { autoSent = S.key; submit(); } // 고르고 확인을 못 누른 경우
}

// ---------- 카드: 누르는 동안에만 문서에 넣는다 ----------
function show() {
  if (!S?.card) return; holding = true;
  const k = S.card.known;
  sheet.innerHTML = `<div class="paper"><h2>${S.card.fake ? '가짜 목격자' : '진짜 목격자'}</h2><p class="small">${S.card.fake ? '3개만 알아요. 아는 척하며 들키지 마세요.' : '못 본 사실은 “못 봤어요”로만 답할 수 있어요.'}</p><dl>${S.case.facts.map((x, f) => `<dt>${esc(x.label)}</dt>${f in k ? `<dd>${esc(x.options[k[f]])}</dd>` : '<dd class="no">못 봄</dd>'}`).join('')}</dl></div>`;
  sheet.hidden = false;
}
function hide() { holding = false; sheet.hidden = true; sheet.innerHTML = ''; }
dock.addEventListener('pointerdown', e => { if (e.target.closest('.hold')) { e.preventDefault(); show(); } });
['pointerup', 'pointercancel', 'blur'].forEach(n => addEventListener(n, () => holding && hide()));
document.addEventListener('visibilitychange', () => { if (document.hidden) hide(); else if (code && S) call('get_state', {p_code: code}, true); });
dock.addEventListener('contextmenu', e => { if (e.target.closest('.hold')) e.preventDefault(); });
dock.addEventListener('keydown', e => { if (e.target.closest('.hold') && [' ', 'Enter'].includes(e.key)) { e.preventDefault(); show(); } });
dock.addEventListener('keyup', e => { if (holding && [' ', 'Enter'].includes(e.key)) hide(); });

// ---------- 행동 ----------
function submit() {
  const k = {p_key: S.key};
  if (S.phase === 'ask' && S.ask.picked == null) return act('ask_fact', {...k, p_fact: sel});
  if (S.phase === 'answer' && S.answer.picked == null) return act('answer_fact', {...k, p_answer: sel});
  if (S.vote && S.vote.picked == null) return act('cast_vote', {...k, p_target: sel});
  if (S.phase === 'last' && S.last.fake === S.me) return act('last_guess', {...k, p_fact: sel});
}
async function share() {
  const url = location.origin + location.pathname + '#' + code;
  if (navigator.share) { try { await navigator.share({title: '거짓말 탐정', text: '네 명 중 한 명은 가짜 목격자! 같이 하자.', url}); return; } catch (e) { if (e.name === 'AbortError') return; } }
  try { await navigator.clipboard.writeText(url); toast('초대 링크를 복사했어요.'); } catch { prompt('이 링크를 복사해 보내 주세요.', url); }
}
document.addEventListener('click', async e => {
  const b = e.target.closest('button'); if (!b || b.disabled) return;
  if (b.dataset.pick != null) { Sound.pick(); sel = Number(b.dataset.pick); return render(); }
  switch (b.dataset.act) {
    case 'share': return share();
    case 'start': return act('start_game');
    case 'bots': return act('set_bots');
    case 'unbot': return act('set_bots', {p_seat: Number(b.dataset.seat)});
    case 'mute': return Sound.toggle();
    case 'ready': return act('set_ready', {p_key: S.key});
    case 'ask': case 'answer': case 'vote': case 'last': return submit();
    case 'leave': if (confirm('방에서 나갈까요?')) { await call('leave_room', {p_code: code}); location.replace(location.pathname + location.search); } return;
  }
});
$('#chatForm').addEventListener('submit', async e => { e.preventDefault(); const i = $('#chatText'), t = i.value.trim(); if (!t) return; const r = await call('send_chat', {p_code: code, p_body: t}); if (r && !r.error) i.value = ''; });

function home(invite) {
  S = null; $('#top').hidden = true; dock.hidden = true; view = '';
  main.innerHTML = `<div class="home"><div><h1 class="serif">거짓말<br>탐정</h1><div class="witness" aria-hidden="true"><span>가</span><span>나</span><span class="odd">?</span><span>라</span></div><p>네 명이 같은 사건을 봤다. 그중 한 명은 거짓말을 한다.</p></div>
    <form class="paper" id="enter"><label>닉네임<input name="nick" maxlength="8" required autocomplete="nickname" value="${esc(store.get('nick'))}" placeholder="8자까지"></label><button class="main">${invite ? '초대받은 방 들어가기' : '방 만들기'}</button>${invite ? '' : '<button class="sub" value="solo">봇 3명과 바로 하기</button>'}<p class="small quiet">${invite ? '회원가입 없이 바로 들어가요.' : '방을 만들면 친구를 부르거나 빈자리를 봇으로 채울 수 있어요.'}</p></form></div>`;
  $('#enter').addEventListener('submit', async e => {
    e.preventDefault(); if (busy) return; busy = true; const btns = e.target.querySelectorAll('button'), solo = e.submitter?.value === 'solo'; btns.forEach(b => b.disabled = true);
    const n = e.target.nick.value.trim(); store.set('nick', n);
    if (await login()) { if (invite) code = invite; await call(invite ? 'join_room' : 'create_room', invite ? {p_code: invite, p_nick: n} : {p_nick: n});
      if (solo && S) { await call('set_bots', {p_code: code}); await call('start_game', {p_code: code}); } }
    busy = false; btns.forEach(b => b.disabled = false); if (S) { view = ''; render(); }
  });
}
async function login() {
  const {data} = await sb.auth.getSession(); if (data.session) return true;
  const {error} = await sb.auth.signInAnonymously();
  if (error) toast('접속하지 못했어요. 잠시 뒤 다시 해 주세요.');
  return !error;
}
async function boot() {
  const invite = location.hash.slice(1).toUpperCase().replace(/[^A-Z0-9]/g, '');
  if (invite) {
    const {data} = await sb.auth.getSession();
    if (data.session) { code = invite; const r = await call('get_state', {p_code: invite}, true); if (r?.ok) return; code = ''; }
  }
  home(invite);
}
addEventListener('hashchange', () => { if (location.hash.slice(1) !== code) location.reload(); });
setInterval(clock, 200);
// 신호가 유실돼도 진행되도록 5초마다 확인하고, 마감 직후에는 바로 확인한다
let last = 0;
setInterval(async () => {
  if (!S || busy) return; const now = performance.now(), due = deadline && now > deadline + 150;
  if (now - last > (due ? 900 : S.phase === 'talk' && S.players.some(p => p.bot) ? 2500 : 5000)) { last = now; const r = await call('get_state', {p_code: code}, true); if (r?.error === 'NOT_MEMBER') { toast('방에서 나왔거나 방이 사라졌어요.'); code = ''; history.replaceState(null, '', location.pathname + location.search); home(''); } }
}, 300);
boot();
})();
