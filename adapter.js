/* =====================================================================
   AI:ON 평가시스템 · Supabase 어댑터
   claude.ai 평가시스템 화면이 쓰는 claude.use('db'|'user'|'downloads')와 같은 모양을
   Supabase(프로젝트 AION_2026) 위에 만들어, 화면 코드는 그대로 쓴다.
   - anon  : 로그인 전 (행사 제목만)
   - judge : 위원(성명+전화번호 → 12시간 세션). RPC로 참가팀과 "자기 점수"만 읽고 씀
   - admin : Supabase Auth 관리자 계정. 표 전체 읽기·쓰기
   4초마다 다시 읽고, 바뀐 부분만 화면에 알린다.
   ===================================================================== */
(function () {
  'use strict';
  const cfg = window.SB_CONFIG || {};
  const configured = !!(cfg.url && cfg.anonKey && window.supabase);
  const client = configured ? window.supabase.createClient(cfg.url, cfg.anonKey, { auth: { persistSession: true, autoRefreshToken: true } }) : null;
  const POLL_MS = 4000;
  const LS = {
    get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
    set(k, v) { try { v == null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch (e) {} }
  };
  document.documentElement.classList.add('web');

  const SB = window.SB = { configured, client, mode: 'anon', isAdmin: false, uid: null, email: null,
    token: LS.get('aionToken'), judgeId: null, lastError: null, event: null };

  /* ---------- 상태와 구독 ---------- */
  let state = { config: { judges: [] }, teams: {}, scores: {} };
  const last = {}; const subs = []; // {kind:'doc'|'col', path, cb, err}
  const clone = v => v == null ? undefined : JSON.parse(JSON.stringify(v));
  const docSnap = (id, data) => ({ id, exists: data != null, data: () => clone(data) });
  const colSnap = m => ({ docs: Object.keys(m).sort().map(k => docSnap(k, m[k])) });
  function valueOf(kind, path) {
    if (kind === 'col') return state[path] || {};
    const [col, id] = path.split('/');
    if (col === 'config') return state.config;
    return (state[col] || {})[id];
  }
  function emit(force) {
    subs.forEach(s => {
      const v = valueOf(s.kind, s.path), str = JSON.stringify(v ?? null);
      if (!force && s.last === str) return; s.last = str;
      try { s.cb(s.kind === 'col' ? colSnap(v) : docSnap(s.path.split('/')[1], v)); } catch (e) { console.error(e); }
    });
  }
  function fail(e) { SB.lastError = e; subs.forEach(s => { if (s.err) try { s.err(e); } catch (x) {} }); }

  /* ---------- 읽기 ---------- */
  async function rows(q) { const { data, error } = await q; if (error) throw error; return data || []; }
  const entryOf = (s, hist) => ({ no: s.no, s1: s.s1, s2: s.s2, absent2: !!s.absent2, memo: s.memo || '', s1At: s.s1_at, s2At: s.s2_at,
    updatedAt: s.updated_at, via: s.via, rev: String(s.rev), hist: hist || [] });
  const judgeCfg = j => ({ id: j.id, name: j.name, org: j.org || '', type: j.type, phoneHash: j.phone_hash || j.phoneSet ? 'set' : null, uid: 'judge:' + j.id });

  async function fetchAdmin() {
    const [st, js, ts, sc, hs] = await Promise.all([
      rows(client.from('settings').select('config')),
      rows(client.from('judges').select('id,name,org,type,phone_hash,active,sort').order('sort').order('id')),
      rows(client.from('teams').select('no,data').order('no')),
      rows(client.from('scores').select('*')),
      rows(client.from('score_history').select('judge_id,no,s1,s2,absent2,memo,updated_at,via,changed_at').order('changed_at').limit(5000))
    ]);
    const config = { ...((st[0] || {}).config || {}), judges: js.filter(j => j.active).map(judgeCfg) };
    const teams = {}; ts.forEach(t => teams[t.no] = { ...(t.data || {}), no: t.no });
    const hist = {}; hs.forEach(h => (hist[h.judge_id + '|' + h.no] = hist[h.judge_id + '|' + h.no] || []).push({ s1: h.s1, s2: h.s2, absent2: !!h.absent2, memo: h.memo || '', updatedAt: h.updated_at, via: h.via }));
    const scores = {};
    sc.forEach(s => { const k = 'judge:' + s.judge_id; (scores[k] = scores[k] || { judgeId: s.judge_id, entries: {} }).entries[s.no] = entryOf(s, (hist[s.judge_id + '|' + s.no] || []).slice(-10)); });
    return { config, teams, scores };
  }
  async function fetchJudge() {
    const { data, error } = await client.rpc('judge_sheet', { p_token: SB.token });
    if (error) {
      if (/로그인이 만료|invalid input syntax for type uuid/.test(error.message || '')) { SB.token = null; LS.set('aionToken', null); location.reload(); }
      throw error;
    }
    const j = data.judge; SB.judgeId = j.id;
    const config = { ...(data.config || {}), judges: [judgeCfg({ ...j, phoneSet: true })] };
    const teams = {}; (data.teams || []).forEach(t => teams[t.no] = { ...(t.data || {}), no: t.no });
    const entries = {}; (data.scores || []).forEach(s => entries[s.no] = entryOf(s));
    return { config, teams, scores: { ['judge:' + j.id]: { judgeId: j.id, entries } } };
  }
  async function loadEvent() {
    try { const r = await client.rpc('event_info'); if (!r.error && r.data) SB.event = r.data; } catch (e) {}
    if (SB.mode === 'anon') state.config = { ...(SB.event || {}), judges: [] };
  }
  let fetching = null, fails = 0;
  async function refresh() {
    if (SB.mode === 'anon') { emit(); return; }
    if (fetching) return fetching;
    fetching = (async () => {
      try { state = SB.mode === 'admin' ? await fetchAdmin() : await fetchJudge(); fails = 0; emit(); }
      catch (e) { console.error(e); if (++fails === 3) fail(e); throw e; }
      finally { fetching = null; }
    })();
    return fetching;
  }

  /* ---------- 쓰기 ---------- */
  function rpcErr(error) { const m = (error && (error.message || error.hint)) || '저장하지 못했습니다'; const e = new Error(m); e.code = /conflict/.test(m) ? 'conflict' : error && error.code; return e; }
  const needAdmin = () => { if (SB.mode !== 'admin') throw new Error('관리자만 할 수 있습니다'); };

  async function setScores(docId, body) {
    const jid = docId.replace(/^judge:/, '');
    const cur = ((state.scores[docId] || {}).entries) || {};
    const changed = Object.entries(body.entries || {}).filter(([no, e]) => !cur[no] || cur[no].rev !== e.rev);
    for (const [no, e] of changed) {
      const args = { p_no: no, p_s1: Array.isArray(e.s1) ? e.s1.map(Number) : null, p_s2: e.absent2 ? null : (Number.isInteger(e.s2) ? e.s2 : null),
                     p_absent2: !!e.absent2, p_memo: e.memo || '', p_base_rev: cur[no] ? Number(cur[no].rev) || 0 : 0 };
      const { error } = SB.mode === 'admin' ? await client.rpc('admin_submit_score', { p_judge: jid, ...args })
                                             : await client.rpc('submit_score', { p_token: SB.token, ...args });
      if (error) throw rpcErr(error);
    }
    await refresh();
  }
  async function updateConfig(patch) {
    needAdmin();
    const { judges, ...rest } = patch;
    if (Object.keys(rest).length) {
      const st = await rows(client.from('settings').select('config'));
      const config = { ...((st[0] || {}).config || {}), ...rest };
      const { error } = await client.from('settings').update({ config, updated_at: new Date().toISOString() }).eq('id', true);
      if (error) throw rpcErr(error);
    }
    if (Array.isArray(judges)) {
      const ids = judges.map(j => j.id);
      const up = judges.map((j, i) => ({ id: j.id, name: j.name, org: j.org || '', type: j.type === '내부' ? '내부' : '외부', sort: i + 1, active: true }));
      let r = await client.from('judges').upsert(up, { onConflict: 'id' }); if (r.error) throw rpcErr(r.error);
      const gone = (state.config.judges || []).map(j => j.id).filter(id => !ids.includes(id));
      for (const id of gone) { r = await client.from('judges').delete().eq('id', id); if (r.error) throw rpcErr(r.error); }
      for (const j of judges) if (j.phoneNew) { r = await client.rpc('admin_set_phone', { p_judge: j.id, p_phone: String(j.phoneNew) }); if (r.error) throw rpcErr(r.error); }
    }
    await refresh();
  }
  async function setTeam(no, data, merge) {
    needAdmin();
    let d = data;
    if (merge) { const cur = await rows(client.from('teams').select('data').eq('no', no)); d = { ...((cur[0] || {}).data || {}), ...data }; }
    const { error } = await client.from('teams').upsert({ no, data: { ...d, no } }, { onConflict: 'no' });
    if (error) throw rpcErr(error);
    await refresh();
  }

  /* ---------- claude.use 모양 ---------- */
  const db = {
    doc(path) {
      const [col, id] = path.split('/');
      return {
        onSnapshot(cb, err) { const s = { kind: 'doc', path, cb, err }; subs.push(s); setTimeout(() => { s.last = JSON.stringify(valueOf('doc', path) ?? null); cb(docSnap(id, valueOf('doc', path))); }); return () => {}; },
        async get() {
          if (col === 'private') { needAdmin(); const r = await rows(client.from('assets').select('data').eq('key', id)); return docSnap(id, r[0] ? { dataUrl: r[0].data } : null); }
          await refresh(); return docSnap(id, valueOf('doc', path));
        },
        async set(body) {
          if (col === 'scores') return setScores(id, body);
          if (col === 'teams') return setTeam(id, body, false);
          if (col === 'private') { needAdmin(); const { error } = await client.from('assets').upsert({ key: id, data: String(body.dataUrl || ''), updated_at: new Date().toISOString() }); if (error) throw rpcErr(error); return; }
          if (col === 'config') return;   /* 서버에 기본값이 이미 있음 */
          throw new Error('지원하지 않는 저장입니다: ' + path);
        },
        async update(patch) {
          if (col === 'config') return updateConfig(patch);
          if (col === 'teams') return setTeam(id, patch, true);
          throw new Error('지원하지 않는 저장입니다: ' + path);
        },
        async delete() {
          needAdmin(); let r;
          if (col === 'scores') r = await client.from('scores').delete().eq('judge_id', id.replace(/^judge:/, ''));
          else if (col === 'teams') r = await client.from('teams').delete().eq('no', id);
          else if (col === 'private') r = await client.from('assets').delete().eq('key', id);
          else throw new Error('지원하지 않는 삭제입니다: ' + path);
          if (r.error) throw rpcErr(r.error);
          await refresh();
        }
      };
    },
    collection(col) {
      return { onSnapshot(cb, err) { const s = { kind: 'col', path: col, cb, err }; subs.push(s); setTimeout(() => { s.last = JSON.stringify(valueOf('col', col)); cb(colSnap(valueOf('col', col))); }); return () => {}; } };
    }
  };
  const user = {
    async canEdit() { return SB.isAdmin; },
    async isOwner() { return SB.isAdmin; },
    async id() { return SB.isAdmin ? SB.uid : (SB.judgeId ? 'judge:' + SB.judgeId : null); }
  };
  const downloads = {
    async save({ filename, data }) {
      const url = URL.createObjectURL(data instanceof Blob ? data : new Blob([data]));
      const a = document.createElement('a'); a.href = url; a.download = filename || 'download';
      document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(url), 4000);
    }
  };

  /* ---------- 로그인 ---------- */
  SB.judgeLogin = async (name, phone) => {
    let dev = LS.get('aionDevice'); if (!dev) { dev = crypto.randomUUID ? crypto.randomUUID() : Date.now().toString(36) + Math.random().toString(36).slice(2); LS.set('aionDevice', dev); }
    const { data, error } = await client.rpc('judge_login', { p_name: name, p_phone: phone, p_device: dev });
    if (error) return { ok: false, error: '로그인하지 못했습니다. 잠시 뒤 다시 시도하세요.' };
    if (!data || data.ok === false || !data.token) return { ok: false, error: (data && data.error) || '로그인하지 못했습니다' };
    LS.set('aionToken', data.token); LS.set('aionSignAsk', '1'); return { ok: true };
  };
  /* 위원 본인 서명: 등록 여부 확인·등록 (이미지는 관리자만 읽음) */
  SB.judgeSignStatus = async () => { if (SB.mode !== 'judge') return null; const r = await client.rpc('judge_sign_status', { p_token: SB.token }); if (r.error) throw r.error; return r.data || { has: false }; };
  SB.judgeSetSign = async dataUrl => { const r = await client.rpc('judge_set_sign', { p_token: SB.token, p_data: dataUrl }); if (r.error) throw new Error((r.error.message || '').replace(/^.*?:\s*/, '') || '서명을 저장하지 못했습니다'); return r.data; };
  SB.adminLogin = async (email, password) => {
    const { error } = await client.auth.signInWithPassword({ email, password });
    if (error) return { ok: false, error: '이메일 또는 비밀번호가 맞지 않습니다' };
    const r = await client.rpc('is_admin');
    if (r.error || r.data !== true) { await client.auth.signOut(); return { ok: false, error: '관리자로 지정되지 않은 계정입니다' }; }
    LS.set('aionToken', null); return { ok: true };
  };
  SB.logout = async () => {
    try { if (SB.mode === 'judge' && SB.token) await client.rpc('judge_logout', { p_token: SB.token }); if (SB.mode === 'admin') await client.auth.signOut(); } catch (e) {}
    LS.set('aionToken', null); location.reload();
  };
  /* 관리자 비밀번호 변경 (임시 비밀번호는 첫 로그인 때 반드시 변경) */
  SB.changePassword = async pw => {
    const { error } = await client.auth.updateUser({ password: pw });
    if (error) return { ok: false, error: /weak|short|least/i.test(error.message || '') ? '비밀번호가 너무 약합니다. 영문·숫자·기호를 섞어 10자 이상으로 정하세요.' : '비밀번호를 바꾸지 못했습니다: ' + error.message };
    await client.rpc('admin_password_changed'); SB.mustChange = false; return { ok: true };
  };
  SB.loginLocks = async () => { const { data, error } = await client.rpc('admin_login_locks'); if (error) throw rpcErr(error); return data || []; };
  SB.unlockJudge = async id => { const { data, error } = await client.rpc('admin_unlock_judge', { p_judge: id }); if (error) throw rpcErr(error); return data; };

  /* ---------- 시작 ---------- */
  SB.ready = (async () => {
    if (!configured) return;
    try {
      const { data: { session } } = await client.auth.getSession();
      if (session) { const r = await client.rpc('is_admin');
        if (!r.error && r.data === true) { SB.mode = 'admin'; SB.isAdmin = true; SB.uid = session.user.id; SB.email = session.user.email;
          const m = await client.rpc('admin_must_change'); SB.mustChange = !m.error && m.data === true; } }
      if (SB.mode === 'anon' && SB.token) SB.mode = 'judge';
      await loadEvent();
      await refresh().catch(() => {});
    } catch (e) { console.error(e); SB.lastError = e; }
    setInterval(() => { if (!document.hidden) refresh().catch(() => {}); }, POLL_MS);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) refresh().catch(() => {}); });
  })();

  window.claude = { async use(name) { if (!configured) return null; await SB.ready;
    return name === 'db' ? db : name === 'user' ? user : name === 'downloads' ? downloads : null; } };
})();
