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

// One reason for the whole session: typing it on any tab fills it on the others.
const REASONS = ['reason', 'review-reason', 'validate-reason'];
for (const id of REASONS) {
  $(id).addEventListener('input', () => { for (const other of REASONS) if (other !== id) $(other).value = $(id).value; });
}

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
  const LABEL = { 'urn:hdw:national-id': 'National ID', 'urn:hdw:research-id': 'Research ID' };
  for (const i of p.identifier ?? []) {
    if (i.value !== p.id) row(LABEL[i.system] ?? i.system.split(/[/:]/).pop().replace(/-/g, ' '), i.value);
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

// The journey: every record as one dated list, once identified and once as research sees it, filterable by kind.
let journey = null;
function renderJourney() {
  if (!journey) return;
  const kind = $('journey-kind').value;
  const pick = (list) => (kind ? list.filter((e) => e.kind === kind) : list);
  events($('own-events'), pick(journey.own), journey.seen);
  events($('research-events'), pick(journey.research), null);
}
function setJourney(own, research, seen) {
  journey = { own, research, seen };
  const kinds = {};
  for (const e of own) kinds[e.kind] = (kinds[e.kind] ?? 0) + 1;
  const sel = $('journey-kind'); sel.replaceChildren();
  const all = document.createElement('option'); all.value = ''; all.textContent = `Everything (${own.length})`; sel.append(all);
  for (const [k, n] of Object.entries(kinds).sort()) {
    const o = document.createElement('option'); o.value = k; o.textContent = `${k} (${n})`; sel.append(o);
  }
  const day = (e) => (e?.date ?? '').slice(0, 10) || '?';
  $('journey-counts').textContent = own.length ? `${own.length} records, ${day(own.at(-1))} to ${day(own[0])}, newest first` : '';
  $('journey-tools').hidden = !own.length;
  renderJourney();
}
$('journey-kind').addEventListener('change', renderJourney);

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
    setJourney(own.events, research.events, seen);
    const hidden = own.events.filter((e) => !seen.has(`${e.kind}/${e.id}`)).length;
    status(`${own.count} records for care, ${research.count} for research` + (hidden ? `; ${hidden} withheld from research.` : '.'));
    $('views').hidden = false;
  } catch (err) {
    status(err.message, true);
  }
});

// Tabs ---------------------------------------------------------------------------------------------------------
const roles = keycloak.tokenParsed?.realm_access?.roles ?? [];
const isSteward = roles.includes('data_steward');
const isAdmin = roles.includes('access_admin');
const TABS = ['find', 'review', 'validate', 'access'];
$('tab-find').hidden = $('tab-review').hidden = !isSteward;
$('tab-validate').hidden = !isSteward;
$('tab-access').hidden = !isAdmin;

function show(tab) {
  for (const t of TABS) $(`tab-${t}`).classList.toggle('on', t === tab);
  $('find').hidden = tab !== 'find';
  $('views').hidden = true;
  $('journey-tools').hidden = true;
  $('review').hidden = tab !== 'review';
  $('validate').hidden = tab !== 'validate';
  $('access').hidden = tab !== 'access';
  status('');
  if (tab === 'review') loadQueue();
  if (tab === 'access') loadAccess();
}
for (const t of TABS) $(`tab-${t}`).addEventListener('click', () => show(t));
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

if (isSteward) {
  call('/api/v1/afya/review', { reason: 'counting the review queue' })
    .then((q) => { $('review-count').textContent = q.count ? `(${q.count})` : ''; }).catch(() => {});
}


// Validate data -------------------------------------------------------------------------------------------------
const el = (tag, text, cls) => { const e = document.createElement(tag); if (text !== undefined) e.textContent = text; if (cls) e.className = cls; return e; };
const FIELD_NAMES = ['given_name', 'family_name', 'birth_date', 'sex', 'phone', 'email', 'address_line', 'city', 'home_facility_id', 'national_id'];
const KIND = { error: 'Build error', conflict: 'Conflict', no_source: 'No source' };
const STATUS = { match: 'matches', differs: 'DIFFERS', missing_in_core: 'missing in curated', missing_in_source: 'missing in source',
                 missing_in_fhir: 'missing in FHIR', not_checked: 'not checked' };
const val = (v, hidden) => (hidden ? '(hidden, only compared)' : v ?? '');

function table(head, rows, statusCol) {
  const t = document.createElement('table');
  const tr = el('tr'); for (const h of head) tr.append(el('th', h)); t.append(tr);
  for (const r of rows) {
    const row = el('tr');
    r.forEach((c, i) => {
      const td = el('td', c);
      if (i === statusCol) td.className = c === STATUS.match ? 'ok' : (c === STATUS.not_checked ? 'dim' : 'bad');
      row.append(td);
    });
    t.append(row);
  }
  return t;
}

let validationSeq = 0;   // a slower, older request must not overwrite a newer answer
async function loadValidation() {
  const mine = ++validationSeq;
  const reason = $('validate-reason').value;
  if (!reason.trim()) { status('Give a reason first.', true); $('validate-reason').focus(); return; }
  try {
    const q = await call(`/api/v1/validation/queue?status=${$('validate-status').value}&kind=${$('validate-kind').value}&limit=100`, { reason });
    if (mine !== validationSeq) return;
    const open = q.summary.filter((s) => s.open).reduce((n, s) => n + s.count, 0);
    $('validate-count').textContent = open ? `(${open})` : '';
    $('validate-summary').textContent = `${q.total} match${q.total === 1 ? '' : 'es'}; ` +
      q.summary.filter((s) => s.open).map((s) => `${s.count} open ${KIND[s.kind].toLowerCase()}`).join(', ') + (open ? '.' : 'nothing open.');
    const box = $('validate-items'); box.replaceChildren();
    if (!q.count) { box.append(el('p', 'Nothing in this list.')); return; }
    const rows = q.items.map((i) => [KIND[i.kind], i.afya_id, i.source_system ? `${i.source_system} ${i.source_patient_id}` : 'none',
      i.differing_fields.join(', '), i.verdict ? `${i.verdict.replace('_', ' ')} (${String(i.reviewed_at).slice(0, 10)}, ${i.reviewer})` : 'not reviewed', '']);
    const t = table(['Kind', 'Afya ID', 'Source record', 'Fields that differ', 'Last decision', ''], rows);
    [...t.querySelectorAll('tr')].slice(1).forEach((tr, n) => {
      const b = el('button', 'Compare'); b.type = 'button'; b.className = 'small';
      b.addEventListener('click', () => openCompare(q.items[n].afya_id));
      tr.lastChild.append(b);
    });
    box.append(t);
    status('');
  } catch (err) { status(err.message, true); }
}

async function openCompare(afya) {
  const reason = $('validate-reason').value;
  if (!reason.trim()) { status('Give a reason first.', true); $('validate-reason').focus(); return; }
  $('compare').hidden = true;
  try {
    status(`Comparing ${afya} across the layers…`);
    const id = encodeURIComponent(afya.trim().toUpperCase());
    const [c, h] = await Promise.all([call(`/api/v1/validation/patient/${id}/compare`, { reason }),
                                      call(`/api/v1/validation/patient/${id}/reviews`, { reason })]);
    $('compare-h').textContent = c.afya_id;
    $('compare').dataset.afya = c.afya_id;
    const banner = $('compare-banner'); banner.replaceChildren();
    banner.className = c.summary.status === 'consistent' ? 'banner good' : 'banner warn';
    banner.append(el('strong', c.summary.status === 'consistent' ? 'The layers agree.' : `${c.summary.issue_count} thing(s) to look at:`));
    if (c.summary.issues.length) { const ul = el('ul'); for (const i of c.summary.issues) ul.append(el('li', i)); banner.append(ul); }
    const src = $('compare-sources'); src.replaceChildren();
    for (const s of c.sources) {
      src.append(el('h4', `Source: ${s.system} ${s.source_patient_id}` + (s.is_current ? ' (the record the build used)' : ' (another record of this person)')));
      src.append(table(['Field', 'In the source', 'In the curated record', 'Result'],
        s.fields.map((f) => [f.field, val(f.source, f.hidden), val(f.core, f.hidden), STATUS[f.status] ?? f.status]), 3));
    }
    if (!c.sources.length) src.append(el('p', 'No source row is linked to this person.'));
    $('compare-fhir').replaceWith(Object.assign(table(['Field', 'Curated record', 'FHIR output', 'Result'],
      c.fhir.fields.map((f) => [f.field, val(f.core, f.hidden), val(f.fhir, f.hidden), STATUS[f.status] ?? f.status]), 3), { id: 'compare-fhir' }));
    const enc = c.counts.encounter;
    const crows = [['Encounters', `${Object.entries(enc.staging).map(([k, v]) => `${k} ${v}`).join(', ') || 'n/a'}`, String(enc.core), String(enc.fhir ?? 'n/a')]];
    for (const [k, v] of Object.entries(c.counts.fhir)) if (k !== 'Encounter' && v) crows.push([k, '', '', String(v)]);
    $('compare-counts').replaceWith(Object.assign(table(['Record type', 'Landed in staging', 'Curated (core)', 'FHIR'], crows), { id: 'compare-counts' }));
    const hist = $('verdict-history'); hist.replaceChildren();
    for (const r of h.reviews) {
      const li = el('li');
      li.append(el('span', String(r.reviewed_at).slice(0, 10), 'date'),
        el('span', `${r.verdict.replace('_', ' ')}${r.fields.length ? ` (${r.fields.join(', ')})` : ''}${r.note ? `: ${r.note}` : ''}`, 'summary'),
        document.createElement('span'), el('span', `${r.reviewer}, ${r.reason}`, 'kind'));
      hist.append(li);
    }
    if (!h.reviews.length) hist.append(el('li', 'No decision recorded yet.'));
    const differ = new Set(c.sources.flatMap((s) => s.differing));
    for (const f of c.fhir.fields) if (f.status !== 'match') differ.add(f.field);
    if (c.summary.issues.some((i) => i.startsWith('Encounters'))) differ.add('encounters');
    const vbox = $('verdict-fields'); vbox.replaceChildren();
    for (const f of [...FIELD_NAMES, 'encounters']) {
      const l = el('label', undefined, 'check'); const i = document.createElement('input');
      i.type = 'checkbox'; i.name = 'vfield'; i.value = f; i.checked = differ.has(f);
      l.append(i, document.createTextNode(` ${f.replace(/_/g, ' ')}`)); vbox.append(l);
    }
    $('verdict').value = c.summary.status === 'consistent' ? 'verified' : 'discrepancy';
    $('compare').hidden = false;
    $('compare').scrollIntoView({ behavior: 'smooth', block: 'start' });
    status('');
  } catch (err) { status(err.message, true); }
}

$('validate-form').addEventListener('submit', (ev) => { ev.preventDefault(); loadValidation(); });
$('validate-open').addEventListener('click', () => { if ($('validate-afya').value.trim()) openCompare($('validate-afya').value); });
$('verdict-form').addEventListener('submit', async (ev) => {
  ev.preventDefault();
  const afya = $('compare').dataset.afya;
  const fields = [...document.querySelectorAll('input[name=vfield]:checked')].map((i) => i.value);
  try {
    await call(`/api/v1/validation/patient/${encodeURIComponent(afya)}/verdict`, { method: 'POST', json: true, reason: $('validate-reason').value,
      body: JSON.stringify({ verdict: $('verdict').value, fields, note: $('verdict-note').value }) });
    status(`Decision recorded for ${afya}.`);
    $('verdict-note').value = '';
    await openCompare(afya);
    loadValidation();
  } catch (err) { status(err.message, true); }
});
if (isSteward) $('tab-validate').addEventListener('click', () => { if ($('validate-reason').value.trim()) loadValidation(); });

// Access grants -------------------------------------------------------------------------------------------------
let accessReady = false;
// Keep the grant form from making a contradictory choice: consent level is for organisations, and aggregate level
// opens summary figures only.
function syncGrant() {
  const person = $('grant-type').value === 'user';
  for (const o of $('grant-level').options) o.disabled = o.value === 'consent' && person;
  if (person && $('grant-level').value === 'consent') $('grant-level').value = 'deidentified';
  const agg = $('grant-level').value === 'aggregate';
  for (const i of document.querySelectorAll('input[name=endpoint]')) {
    i.disabled = agg && i.value !== 'aggregate';
    if (agg) i.checked = i.value === 'aggregate';
    else if (wasAggregate) i.checked = false;   // leaving aggregate level: drop the choice that was forced
  }
  wasAggregate = agg;
}
let wasAggregate = false;
let accessSeq = 0;
async function loadAccess() {
  const mine = ++accessSeq;
  try {
    if (!accessReady) {
      const cat = await call('/api/v1/access/endpoints', { reason: 'managing access grants' });
      const lv = $('grant-level'); lv.replaceChildren();
      for (const l of cat.levels) { const o = el('option', l.level); o.value = l.level; o.title = l.meaning; lv.append(o); }
      const hint = () => { $('grant-level-hint').textContent = cat.levels.find((l) => l.level === lv.value)?.meaning ?? ''; };
      lv.value = 'deidentified';   // the least-privileged record level is the default; widen it on purpose
      lv.addEventListener('change', () => { hint(); syncGrant(); }); hint();
      $('grant-type').addEventListener('change', syncGrant);
      const box = (parent, items, name, label) => {
        parent.replaceChildren();
        for (const it of items) {
          const l = el('label', undefined, 'check'); const i = document.createElement('input');
          i.type = 'checkbox'; i.name = name; i.value = it.value; l.append(i, document.createTextNode(` ${it.label ?? it.value}`)); parent.append(l);
        }
      };
      const groups = [
        ['FHIR resources', (e) => e.startsWith('fhir:'), (e) => (e === 'fhir:*' ? 'All FHIR resources' : e.slice(5))],
        ['Datasets', (e) => e.startsWith('dataset:'), (e) => (e === 'dataset:*' ? 'All datasets' : e.slice(8))],
        ['Other', (e) => !e.includes(':'), (e) => (e === 'aggregate' ? 'Summary figures (aggregate)' : 'Audit trail')],
      ];
      const host = $('grant-endpoints'); host.replaceChildren();
      for (const [title, test, label] of groups) {
        const g = el('div', undefined, 'group'); g.append(el('h5', title));
        const row = el('div', undefined, 'checks');
        for (const e of cat.endpoints.filter(test)) {
          const l = el('label', undefined, e.endsWith(':*') ? 'check all' : 'check'); const i = document.createElement('input');
          i.type = 'checkbox'; i.name = 'endpoint'; i.value = e; l.append(i, document.createTextNode(` ${label(e)}`)); row.append(l);
        }
        g.append(row); host.append(g);
      }
      box($('grant-purposes'), cat.purposes.map((p) => ({ value: p.purpose, label: `${p.purpose}: ${p.meaning}` })), 'purpose');
      syncGrant();
      accessReady = true;
    }
    const q = new URLSearchParams({ state: $('grant-state').value });
    if ($('grant-who').value.trim()) q.set('grantee_id', $('grant-who').value.trim());
    const g = await call(`/api/v1/access/grants?${q}`, { reason: 'listing access grants' });
    if (mine !== accessSeq) return;
    const list = $('grant-list'); list.replaceChildren();
    if (!g.count) { list.append(el('p', 'No grants in this list.')); return; }
    const rows = g.grants.map((x) => [String(x.id), `${x.grantee_type === 'organisation' ? 'Organisation' : 'Person'} ${x.grantee_id}` + (x.label ? ` (${x.label})` : ''),
      x.level, x.endpoints.join(', '), x.purposes.join(', '), String(x.expires_at).slice(0, 10),
      x.revoked_at ? `revoked ${String(x.revoked_at).slice(0, 10)} by ${x.revoked_by}: ${x.revoked_reason}` : `by ${x.created_by}`, '']);
    const t = table(['No.', 'Grantee', 'Level', 'Endpoints', 'Purposes', 'Ends', 'Granted / revoked', ''], rows);
    [...t.querySelectorAll('tr')].slice(1).forEach((tr, n) => {
      if (g.grants[n].revoked_at) return;
      const b = el('button', 'Revoke'); b.type = 'button'; b.className = 'small different';
      b.addEventListener('click', async () => {
        const reason = $('revoke-reason').value;
        if (reason.trim().length < 3) { status('Give a reason for revoking first.', true); $('revoke-reason').focus(); return; }
        try {
          await call(`/api/v1/access/grants/${g.grants[n].id}/revoke`, { method: 'POST', json: true, body: JSON.stringify({ reason }) });
          status(`Grant ${g.grants[n].id} revoked.`); loadAccess();
        } catch (err) { status(err.message, true); }
      });
      tr.lastChild.append(b);
    });
    list.append(t);
  } catch (err) { status(err.message, true); }
}
$('grant-filter').addEventListener('submit', (ev) => { ev.preventDefault(); loadAccess(); });
$('grant-form').addEventListener('submit', async (ev) => {
  ev.preventDefault();
  const picked = (name) => [...document.querySelectorAll(`input[name=${name}]:checked`)].map((i) => i.value);
  try {
    const out = await call('/api/v1/access/grants', { method: 'POST', json: true, body: JSON.stringify({
      grantee_type: $('grant-type').value, grantee_id: $('grant-id').value.trim(), label: $('grant-label').value,
      endpoints: picked('endpoint'), level: $('grant-level').value, purposes: picked('purpose'),
      expires_in_days: Number($('grant-days').value), reason: $('grant-reason').value }) });
    status(`Grant ${out.id} created: ${out.grantee_id} gets ${out.level} on ${out.endpoints.join(', ')} until ${String(out.expires_at).slice(0, 10)}.`);
    $('grant-id').value = ''; $('grant-reason').value = '';
    loadAccess();
  } catch (err) { status(err.message, true); }
});

// An access administrator who is not a data steward starts on the grants tab. Last, so everything it uses is declared.
if (!isSteward && isAdmin) show('access');
