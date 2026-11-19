// Records viewer: a data steward types an identifier and sees the person's record twice, side by side: as care sees
// it, and exactly as research sees it (X-View: research). Signs in with Keycloak (client records-viewer, PKCE). All
// text is set with textContent, never as HTML. Nothing is stored in the browser.
import Keycloak from '/viewer/vendor/keycloak.js';

const $ = (id) => document.getElementById(id);
const config = await (await fetch('/viewer/config.json')).json();
const keycloak = new Keycloak({ url: config.keycloak_url, realm: config.realm, clientId: config.client_id });
await keycloak.init({ onLoad: 'login-required', pkceMethod: 'S256', checkLoginIframe: false, scope: 'openid user/*.rs' });
$('who').textContent = `Signed in as ${keycloak.tokenParsed?.preferred_username ?? 'unknown'}.`;
$('signout').addEventListener('click', () => keycloak.logout({ redirectUri: location.href }));
$('system').addEventListener('change', () => { $('insurer-label').hidden = $('system').value !== 'insurer'; });

const status = (text, error = false) => { $('status').textContent = text; $('status').className = error ? 'error' : ''; };

async function call(path, { method = 'GET', body, research = false, json = false, reason = $('reason').value } = {}) {
  await keycloak.updateToken(30);
  const headers = { Authorization: `Bearer ${keycloak.token}`, 'X-Purpose-Of-Use': 'HOPERAT',
                    'X-Access-Reason': reason.trim() };
  if (research) headers['X-View'] = 'research';
  if (body) headers['Content-Type'] = json ? 'application/json' : 'application/x-www-form-urlencoded';
  const r = await fetch(path, { method, headers, body });
  const data = await r.json().catch(() => ({}));
  if (!r.ok) {
    const why = data.issue?.map((i) => i.diagnostics).join(' ') || data.message || r.statusText;
    throw new Error(`${r.status}: ${why}`);
  }
  return data;
}

function person(dl, p, research) {
  dl.replaceChildren();
  const row = (k, v) => {
    if (!v) return;
    const dt = document.createElement('dt'); dt.textContent = k;
    const dd = document.createElement('dd'); dd.textContent = v;
    dl.append(dt, dd);
  };
  if (!p) { row('Person', research ? 'not visible to research (consent or a sensitivity label)' : 'not visible'); return; }
  const name = (p.name ?? []).map((n) => [...(n.given ?? []), n.family].filter(Boolean).join(' ')).join(', ');
  row(research ? 'Research ID' : 'Afya ID', p.id);
  row('Name', name || 'removed');
  row('Date of birth', p.birthDate);
  row('Sex', p.gender);
  for (const i of p.identifier ?? []) {
    if (i.value !== p.id) row(i.system.split('/').pop().replace(/-/g, ' '), i.value);
  }
  row('Phone, email', (p.telecom ?? []).map((t) => t.value).join(', ') || (research ? 'removed' : ''));
}

function events(ol, list, others) {
  ol.replaceChildren();
  for (const e of list) {
    const li = document.createElement('li');
    if (others && !others.has(`${e.kind}/${e.id}`)) li.className = 'withheld';
    const date = document.createElement('span'); date.className = 'date'; date.textContent = (e.date ?? '').slice(0, 10);
    const text = document.createElement('span'); text.className = 'summary'; text.textContent = e.summary || e.kind;
    const kind = document.createElement('span'); kind.className = 'kind'; kind.textContent = e.kind;
    li.append(date, text, document.createElement('span'), kind);
    ol.append(li);
  }
  if (!list.length) { const li = document.createElement('li'); li.textContent = 'Nothing visible.'; ol.append(li); }
}

$('find').addEventListener('submit', async (ev) => {
  ev.preventDefault();
  $('views').hidden = true;
  try {
    let afya = $('value').value.trim().toUpperCase();
    if ($('system').value !== 'afya') {
      const system = $('system').value === 'insurer' ? `insurer/${$('insurer').value}` : $('system').value;
      status('Looking the person up…');
      const found = await call('/fhir/Patient/_search', { method: 'POST',
        body: new URLSearchParams({ identifier: `${system}|${$('value').value}` }) });
      if (!found.total) { status('No person found with that number.'); return; }
      afya = found.entry[0].resource.id;
    }
    status(`Opening ${afya}…`);
    const [own, research] = await Promise.all([
      call(`/api/v1/afya/${encodeURIComponent(afya)}/timeline`),
      call(`/api/v1/afya/${encodeURIComponent(afya)}/timeline`, { research: true }),
    ]);
    person($('own-person'), own.patient, false);
    person($('research-person'), research.patient, true);
    const seen = new Set(research.events.map((e) => `${e.kind}/${e.id}`));
    events($('own-events'), own.events, seen);
    events($('research-events'), research.events, null);
    const hidden = own.events.filter((e) => !seen.has(`${e.kind}/${e.id}`)).length;
    status(`${own.count} records for care, ${research.count} for research` + (hidden ? `; ${hidden} withheld from research.` : '.'));
    $('views').hidden = false;
  } catch (err) {
    status(err.message, true);
  }
});

// Review queue ------------------------------------------------------------------------------------------------
function show(tab) {
  const review = tab === 'review';
  $('tab-find').classList.toggle('on', !review);
  $('tab-review').classList.toggle('on', review);
  $('find').hidden = review;
  $('views').hidden = true;
  $('review').hidden = !review;
  status('');
  if (review) loadQueue();
}
$('tab-find').addEventListener('click', () => show('find'));
$('tab-review').addEventListener('click', () => show('review'));

function card(p, extra, provisional) {
  const div = document.createElement('div');
  div.className = provisional ? 'card provisional' : 'card';
  const dl = document.createElement('dl');
  person(dl, p, false);
  const add = (k, v) => { const dt = document.createElement('dt'); dt.textContent = k; const dd = document.createElement('dd'); dd.textContent = v; dl.append(dt, dd); };
  if (p) add('Visits', String(p.visits ?? 0));
  for (const [k, v] of extra) add(k, v);
  div.append(dl);
  return div;
}

async function decide(item, decision, afyaId) {
  const reason = $('review-reason').value;
  if (!reason.trim()) { status('Give a reason first.', true); $('review-reason').focus(); return; }
  try {
    await call(`/api/v1/afya/review/${item}`, { method: 'POST', json: true, reason,
      body: JSON.stringify(decision === 'same' ? { decision, afya_id: afyaId } : { decision }) });
    status(decision === 'same' ? `Item ${item}: linked to ${afyaId}; the records merge at the next build.`
                               : `Item ${item}: kept as a different person.`);
    loadQueue();
  } catch (err) { status(err.message, true); }
}

async function loadQueue() {
  const box = $('review-items');
  try {
    const q = await call('/api/v1/afya/review', { reason: $('review-reason').value || 'opening the review queue' });
    $('review-count').textContent = q.count ? `(${q.count})` : '';
    box.replaceChildren();
    if (!q.count) { const p = document.createElement('p'); p.textContent = 'Nothing waiting.'; box.append(p); return; }
    for (const it of q.items) {
      const div = document.createElement('div'); div.className = 'item';
      const h = document.createElement('h3');
      h.textContent = `Item ${it.id} · ${String(it.created_at).slice(0, 10)} · ${it.reason}`;
      const pair = document.createElement('div'); pair.className = 'pair';
      pair.append(card(it.provisional, [['Status', 'provisional, new record']], true));
      for (const c of it.candidates) {
        const cd = card(c.patient, [['Match score', String(c.score)]], false);
        const same = document.createElement('button'); same.type = 'button'; same.textContent = 'Same person';
        same.addEventListener('click', () => decide(it.id, 'same', c.afya_id));
        cd.append(same);
        pair.append(cd);
      }
      const diff = document.createElement('button'); diff.type = 'button'; diff.className = 'different';
      diff.textContent = 'A different person';
      diff.addEventListener('click', () => decide(it.id, 'different'));
      div.append(h, pair, diff);
      box.append(div);
    }
  } catch (err) { status(err.message, true); }
}

call('/api/v1/afya/review', { reason: 'counting the review queue' })
  .then((q) => { $('review-count').textContent = q.count ? `(${q.count})` : ''; }).catch(() => {});
