/**
 * MIND admin console — illustrated handbook + live feedback.
 *   https://api.matterya.com/mind
 */
import type { Request, Response } from 'express';
import { hasOpsAccess, handleOpsLogin } from './ops-page.js';
import { getMindStatus, readMindDoc } from './mind-status.js';
import { getUserDossier, searchPeople } from './mind-people.js';
import { getNewUsersReport } from '../admin/admin.service.js';

function escapeHtml(s: string): string {
  return s
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

/** Minimal markdown → HTML for admin docs (headings, lists, code, tables-ish). */
export function mdToSafeHtml(md: string): string {
  const lines = md.replace(/\r\n/g, '\n').split('\n');
  const out: string[] = [];
  let inCode = false;
  let inUl = false;
  const flushUl = () => {
    if (inUl) {
      out.push('</ul>');
      inUl = false;
    }
  };
  for (const raw of lines) {
    if (raw.startsWith('```')) {
      flushUl();
      if (inCode) {
        out.push('</code></pre>');
        inCode = false;
      } else {
        out.push('<pre class="mdcode"><code>');
        inCode = true;
      }
      continue;
    }
    if (inCode) {
      out.push(escapeHtml(raw) + '\n');
      continue;
    }
    if (/^\s*\|/.test(raw) && raw.includes('|')) {
      flushUl();
      // Keep tables as preformatted for reliability
      out.push(`<pre class="mdtable">${escapeHtml(raw)}</pre>`);
      continue;
    }
    const h = raw.match(/^(#{1,3})\s+(.*)$/);
    if (h) {
      flushUl();
      const level = h[1]!.length;
      out.push(`<h${level}>${escapeHtml(h[2]!)}</h${level}>`);
      continue;
    }
    if (/^\s*[-*]\s+/.test(raw)) {
      if (!inUl) {
        out.push('<ul>');
        inUl = true;
      }
      out.push(`<li>${escapeHtml(raw.replace(/^\s*[-*]\s+/, ''))}</li>`);
      continue;
    }
    flushUl();
    if (!raw.trim()) {
      out.push('<br/>');
      continue;
    }
    let line = escapeHtml(raw);
    line = line.replace(/\*\*([^*]+)\*\*/g, '<strong>$1</strong>');
    line = line.replace(/`([^`]+)`/g, '<code>$1</code>');
    out.push(`<p>${line}</p>`);
  }
  flushUl();
  if (inCode) out.push('</code></pre>');
  return out.join('\n');
}

function loginHtml(err?: string): string {
  const error = err ? `<p class="err">${escapeHtml(err)}</p>` : '';
  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>Matterya · MIND</title>
  <style>
    :root { --paper:#f8f6f2; --ink:#2c2825; --muted:#7a736c; --accent:#7b6347; --border:#ddd6cc; --surface:#fffcf8; }
    * { box-sizing: border-box; }
    body { margin:0; min-height:100vh; display:grid; place-items:center;
      font-family: system-ui, -apple-system, sans-serif;
      background: radial-gradient(1200px 600px at 20% 0%, #efe8dc 0%, var(--paper) 55%); color:var(--ink); }
    .card { width:min(440px,92vw); background:var(--surface); border:1px solid var(--border);
      border-radius:18px; padding:28px 26px; box-shadow:0 18px 40px rgba(44,40,37,0.08); }
    .mark { font-size:11px; font-weight:700; letter-spacing:0.22em; text-transform:uppercase; color:var(--accent); }
    h1 { margin:10px 0 6px; font-size:1.55rem; font-weight:500; font-family: ui-serif, Georgia, serif; }
    .sub { color:var(--muted); font-size:0.95rem; line-height:1.45; margin:0 0 20px; }
    label { display:block; font-size:12px; font-weight:600; color:var(--muted); margin-bottom:6px; }
    input { width:100%; padding:12px 14px; border-radius:10px; border:1px solid var(--border); font-size:15px; }
    button { margin-top:16px; width:100%; border:0; border-radius:999px; padding:12px 16px;
      background:var(--accent); color:#fff; font-weight:650; cursor:pointer; }
    .err { color:#b91c1c; font-size:13px; }
  </style>
</head>
<body>
  <form class="card" method="post" action="/mind/login">
    <div class="mark">Matterya</div>
    <h1>MIND</h1>
    <p class="sub">Intelligence &amp; Discovery admin console. Same password as Pipeline / Reports.</p>
    ${error}
    <label for="password">Password</label>
    <input id="password" name="password" type="password" required autofocus/>
    <input type="hidden" name="next" value="/mind"/>
    <button type="submit">Open MIND</button>
  </form>
</body>
</html>`;
}

function mindHtml(): string {
  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1"/>
  <title>Matterya · MIND Admin</title>
  <style>
    :root {
      --paper:#f8f6f2; --ink:#2c2825; --muted:#7a736c; --accent:#7b6347;
      --border:#ddd6cc; --surface:#fffcf8; --ok:#166534; --bad:#991b1b; --warn:#92400e;
    }
    * { box-sizing: border-box; }
    body { margin:0; font-family: system-ui, -apple-system, sans-serif; background:var(--paper); color:var(--ink); }
    header { padding:18px 22px; border-bottom:1px solid var(--border); background:var(--surface);
      display:flex; flex-wrap:wrap; gap:12px; align-items:center; justify-content:space-between; }
    .mark { font-size:11px; font-weight:700; letter-spacing:0.2em; text-transform:uppercase; color:var(--accent); }
    h1 { margin:4px 0 0; font-size:1.45rem; font-weight:500; font-family: ui-serif, Georgia, serif; }
    .tabs { display:flex; gap:6px; flex-wrap:wrap; padding:12px 16px 0; max-width:1200px; margin:0 auto; }
    .tab {
      border:1px solid var(--border); background:#efe8dc; color:var(--ink);
      border-radius:999px; padding:8px 14px; font-size:13px; font-weight:650; cursor:pointer;
      text-decoration:none; display:inline-block;
    }
    .tab.active { background:var(--accent); color:#fff; border-color:var(--accent); }
    main { max-width:1200px; margin:0 auto; padding:16px 16px 64px; }
    .panel { display:none; }
    .panel.active { display:block; }
    .card { background:var(--surface); border:1px solid var(--border); border-radius:16px; padding:18px 20px; margin-bottom:14px; }
    .grid { display:grid; grid-template-columns:repeat(auto-fit,minmax(150px,1fr)); gap:12px; }
    .stat { background:#f3efe8; border-radius:12px; padding:14px 16px; }
    .stat .n { font-size:1.55rem; font-weight:700; font-variant-numeric:tabular-nums; }
    .stat .l { font-size:11px; color:var(--muted); margin-top:4px; font-weight:700; letter-spacing:0.04em; text-transform:uppercase; }
    .pill { display:inline-block; padding:4px 10px; border-radius:999px; font-size:12px; font-weight:600;
      background:#e8e2d8; margin-right:6px; margin-bottom:4px; }
    .pill.ok { background:#dcfce7; color:var(--ok); }
    .pill.warn { background:#fef3c7; color:var(--warn); }
    .pill.bad { background:#fee2e2; color:var(--bad); }
    .muted { color:var(--muted); font-size:14px; line-height:1.55; }
    .bar { height:12px; background:#e8e2d8; border-radius:999px; overflow:hidden; margin-top:10px; }
    .bar > i { display:block; height:100%; width:0%; background:linear-gradient(90deg,#7b6347,#a78b66); transition:width .4s ease; }
    h2 { font-family: ui-serif, Georgia, serif; font-weight:500; font-size:1.25rem; margin:0 0 8px; }
    h3 { font-size:0.95rem; margin:16px 0 8px; }
    .arch {
      display:grid; grid-template-columns:repeat(auto-fit,minmax(120px,1fr)); gap:8px; align-items:stretch;
    }
    .arch .box {
      background:#0c0a09; color:#e7e5e4; border-radius:12px; padding:12px; font-size:12px; text-align:center;
      line-height:1.35;
    }
    .arch .box strong { display:block; color:#fbbf24; margin-bottom:4px; font-size:11px; letter-spacing:0.06em; text-transform:uppercase; }
    .arch .arrow { display:flex; align-items:center; justify-content:center; color:var(--muted); font-size:18px; }
    table.gap { width:100%; border-collapse:collapse; font-size:13px; }
    table.gap th, table.gap td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--border); vertical-align:top; }
    table.gap th { font-size:11px; text-transform:uppercase; letter-spacing:0.04em; color:var(--muted); }
    .users-tools { display:flex; gap:12px; flex-wrap:wrap; align-items:flex-end; margin-top:12px; }
    .users-tools label { display:flex; flex-direction:column; gap:6px; font-size:12px; color:var(--muted); }
    .users-tools select, .users-tools button {
      padding:10px 12px; border-radius:10px; border:1px solid var(--border);
      background:var(--surface); color:var(--ink); font-size:14px; cursor:pointer;
    }
    .users-tools button.primary { background:var(--accent); color:#fff; border-color:var(--accent); font-weight:600; }
    .bar-chart {
      display:flex; align-items:flex-end; gap:4px; min-height:180px; padding:12px 8px 8px;
      border:1px solid var(--border); border-radius:12px; background:rgba(0,0,0,0.12); overflow-x:auto; margin-top:12px;
    }
    .bar-col { flex:1 0 16px; min-width:12px; max-width:36px; height:160px; display:flex; flex-direction:column; align-items:center; justify-content:flex-end; gap:4px; }
    .bar-col .v { font-size:10px; color:var(--muted); min-height:12px; }
    .bar-col .b { width:100%; min-height:2px; border-radius:6px 6px 2px 2px; background:linear-gradient(180deg,#14b8a6,#0f766e); }
    .bar-col .d { font-size:9px; color:var(--muted); white-space:nowrap; }
    table.users { width:100%; border-collapse:collapse; font-size:13px; margin-top:16px; }
    table.users th, table.users td { text-align:left; padding:8px 10px; border-bottom:1px solid var(--border); vertical-align:top; }
    table.users th { font-size:11px; text-transform:uppercase; letter-spacing:0.04em; color:var(--muted); }
    table.users .mono { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12px; word-break:break-all; }
    .dot { width:10px; height:10px; border-radius:50%; display:inline-block; margin-right:6px; }
    .dot.g { background:#16a34a; } .dot.a { background:#d97706; } .dot.m { background:#a8a29e; }
    #liveLog, #docBody {
      background:#0c0a09; color:#e7e5e4; padding:14px 16px; border-radius:12px;
      min-height:180px; max-height:52vh; overflow:auto; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
      font-size:12px; line-height:1.55; white-space:pre-wrap; word-break:break-word;
    }
    #docBody { font-family: system-ui, sans-serif; white-space:normal; background:var(--surface); color:var(--ink); border:1px solid var(--border); }
    #docBody h1,#docBody h2,#docBody h3 { font-family: ui-serif, Georgia, serif; }
    #docBody .mdcode, #docBody .mdtable { background:#0c0a09; color:#e7e5e4; padding:10px; border-radius:8px; overflow:auto; font-size:12px; }
    #docBody code { background:#efe8dc; padding:1px 5px; border-radius:4px; font-size:0.9em; }
    #docBody .mdcode code { background:transparent; color:inherit; padding:0; }
    .docnav { display:flex; flex-wrap:wrap; gap:6px; margin-bottom:12px; }
    .docnav button { border:1px solid var(--border); background:#efe8dc; border-radius:999px; padding:7px 12px; font-weight:650; font-size:12px; cursor:pointer; }
    .docnav button.active { background:var(--accent); color:#fff; border-color:var(--accent); }
    a.out { color:var(--accent); font-size:13px; }
    .two { display:grid; grid-template-columns:1.2fr 1fr; gap:14px; }
    @media (max-width:900px) { .two { grid-template-columns:1fr; } }
    .room { display:flex; justify-content:space-between; gap:8px; padding:8px 0; border-bottom:1px solid var(--border); font-size:14px; }
    .help { margin:0; padding-left:18px; color:var(--muted); font-size:13px; line-height:1.55; }
  </style>
</head>
<body>
  <header>
    <div>
      <div class="mark">Matterya ops · MIND</div>
      <h1>Intelligence &amp; Discovery</h1>
    </div>
    <div style="display:flex;gap:14px;align-items:center;flex-wrap:wrap">
      <span class="pill" id="policyPill">policy…</span>
      <span class="pill" id="ledgerFlag">ledger…</span>
      <a class="out" href="/management">Management</a>
      <a class="out" href="/mind/logout">Log out</a>
    </div>
  </header>

  <div class="tabs">
    <button type="button" class="tab active" data-tab="overview">Overview</button>
    <button type="button" class="tab" data-tab="live">Live system</button>
    <button type="button" class="tab" data-tab="users">Users</button>
    <button type="button" class="tab" data-tab="people">People</button>
    <button type="button" class="tab" data-tab="arch">Architecture</button>
    <button type="button" class="tab" data-tab="gaps">Gap matrix</button>
    <button type="button" class="tab" data-tab="masq">Masquerade</button>
    <button type="button" class="tab" data-tab="docs">Docs &amp; handbook</button>
    <button type="button" class="tab" data-tab="roadmap">Roadmap</button>
  </div>

  <main>
    <section class="panel active" id="panel-overview">
      <div class="card">
        <h2>What is MIND?</h2>
        <p class="muted" id="purposeBlurb">Loading purpose…</p>
        <ul class="help">
          <li>This console documents what is <em>actually deployed</em>, not only the handbook ideal.</li>
          <li>Handbook name <code>mind_feed_exposure</code> maps to Matterya table <code>feed_video_delivery</code> (ADR 0001).</li>
          <li>Feeds stay on REST in Phase 1 (ADR 0002). GraphQL FeedItem is roadmap.</li>
          <li>Numbers below refresh every 5s from <code>/mind/api/status</code>.</li>
        </ul>
      </div>
      <div class="grid" id="overviewStats"></div>
      <div class="card">
        <h2>Product surfaces (§1)</h2>
        <p class="muted">Every surface MIND powers today — HTTP route, ledger key, client, namespace.</p>
        <div id="surfaceCatalog"></div>
      </div>
      <div class="card">
        <h2>Admin guide (plain language)</h2>
        <div class="two">
          <div>
            <h3>When something looks wrong</h3>
            <ul class="help">
              <li><strong>Same video repeating</strong> → Live system → Ledger. If policy is <code>cursor</code>, ledger is off or failing.</li>
              <li><strong>Masquerade empty</strong> → Masquerade tab → room post counts + seed bar.</li>
              <li><strong>Odd ranking</strong> → note policy version pill; check engagement/hour + interest featureHits.</li>
            </ul>
          </div>
          <div>
            <h3>Phase 1 → 4.v2</h3>
            <ul class="help">
              <li>Gap matrix §1–§13, §19 shipped (incl. Sparks multimodal thumbs).</li>
              <li>§14 ads audit on creator insights (partial); auction/revshare gated. §15 GraphQL FeedItem remains REST (ADR 0002). §18 eval stub; Phase 5 gated (ADR 0004).</li>
            </ul>
          </div>
        </div>
      </div>
    </section>

    <section class="panel" id="panel-live">
      <div class="grid" id="liveStats"></div>
      <div class="card">
        <h2>Living Feed organism</h2>
        <p class="muted">Zoom user → bubble → cell → tissue. Polls <code>/mind/api/organism</code>. Targets: repeat_rate≈0, explore ε≈0.12, official must-see completion.</p>
        <div id="organismVitals" class="muted">Loading organism…</div>
      </div>
      <div class="card">
        <h2>Delivery ledger by surface</h2>
        <p class="muted">At-most-once reservations (handbook §11). Unique per user + surface + canonical media key.</p>
        <div id="surfaceTable"></div>
      </div>
      <div class="two">
        <div class="card">
          <h2>Engagement (last hour)</h2>
          <p class="muted">Allowlisted client events → <code>entity_engagement_events</code> + Kafka. Meta is scrubbed (no email/token/GPS).</p>
          <div id="eventTypes"></div>
        </div>
        <div class="card">
          <h2>Rank decisions (24h)</h2>
          <p class="muted">From <code>recommendation_decisions</code> — why a batch was served.</p>
          <div id="decisions"></div>
        </div>
      </div>
      <div class="card">
        <h2>Guardian (MIND-024)</h2>
        <p class="muted">Report + text-moderation queue depth. Appeals stay on <code>/admin/reports</code>.</p>
        <div class="grid" id="guardianStats"></div>
        <div id="guardianQueue" style="margin-top:10px"></div>
        <p class="muted" id="guardianNote" style="margin-top:8px"></p>
      </div>
      <div class="card">
        <h2>Seed pipeline (local host)</h2>
        <p class="muted" id="seedMeta">…</p>
        <div class="bar"><i id="seedBar"></i></div>
        <p class="muted" id="seedLine" style="margin-top:8px;font-family:ui-monospace,monospace;font-size:12px"></p>
      </div>
      <div class="card">
        <h2>Live feedback</h2>
        <p class="muted">Recent sanitized delivery + decision lines (no emails / tokens).</p>
        <div id="liveLog">Waiting for status…</div>
      </div>
    </section>

    <section class="panel" id="panel-users">
      <div class="card">
        <h2>New users report</h2>
        <p class="muted">Signups by date with daily diagram. Every new account also emails <code>info@matterya.com</code> with details (create only — not confirm reissue).</p>
        <div class="users-tools">
          <label>
            Period
            <select id="usersPeriod">
              <option value="7d">Last 7 days</option>
              <option value="30d" selected>Last 30 days</option>
              <option value="90d">Last 90 days</option>
              <option value="365d">Last 365 days</option>
              <option value="all">All time</option>
            </select>
          </label>
          <button type="button" class="primary" id="usersReportBtn">Generate report</button>
          <span class="muted" id="usersMeta"></span>
        </div>
        <p class="err" id="usersError" style="display:none;margin-top:10px"></p>
        <div id="usersChart"></div>
        <div id="usersTableWrap"></div>
      </div>
    </section>

    <section class="panel" id="panel-people">
      <div class="card">
        <h2>People — interest dossier</h2>
        <p class="muted">Ops-only. <strong>Real humans only</strong> — pipeline seeds (<code>@seed.matterya.internal</code>) and test harness accounts are hidden. Search by name, @username, email, or UUID. Dossier: profile, hub/country interests, creator affinity, engagement, deliveries, <strong>multimodal lane</strong> (thumbs tagged <code>mm_ann</code>), neighbors, recent rank decisions.</p>
        <div style="display:flex;gap:10px;flex-wrap:wrap;margin-top:12px;align-items:center">
          <input id="peopleQ" type="search" placeholder="Search name, @username, email, or uuid…"
            style="flex:1;min-width:220px;padding:10px 12px;border:1px solid var(--border);border-radius:10px;background:var(--surface);color:var(--ink);font-size:15px"/>
          <button type="button" id="peopleSearchBtn" class="out" style="cursor:pointer">Search</button>
          <button type="button" id="peopleActiveBtn" class="out" style="cursor:pointer">Most active (7d)</button>
        </div>
        <div id="peopleHits" style="margin-top:14px"></div>
        <p class="muted" style="margin-top:10px">Click a person → dossier opens with <strong>interest chips</strong> and a <strong>thumb grid</strong> of what multimodal actually boosted for them.</p>
      </div>
      <div id="peopleDossier" class="card" style="display:none">
        <div id="peopleHead"></div>
        <div class="grid" id="peopleStats" style="margin:14px 0"></div>
        <div style="margin:16px 0;padding:14px;border:1px solid var(--border);border-radius:12px;background:var(--surface)">
          <div style="display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap">
            <h3 style="margin:0">What they actually like <span class="muted" style="font-weight:400;font-size:13px">(natural-language report from watches / likes)</span></h3>
            <button type="button" id="peopleLikesCopy" class="out" style="cursor:pointer;font-size:12px">Copy report</button>
          </div>
          <p id="peopleLikesSummary" class="muted" style="margin:8px 0 10px">—</p>
          <pre id="peopleLikesReport" style="margin:0;white-space:pre-wrap;word-break:break-word;font-family:ui-monospace,Menlo,monospace;font-size:12px;line-height:1.45;max-height:420px;overflow:auto;background:#1a1816;color:#f2ebe3;padding:12px;border-radius:10px"></pre>
        </div>
        <div class="two">
          <div>
            <h3>Hub interests (bubbles the ranker uses)</h3>
            <div id="peopleHubs" class="muted">—</div>
            <h3 style="margin-top:14px">Countries</h3>
            <div id="peopleCountries" class="muted">—</div>
            <h3 style="margin-top:14px">Media taste</h3>
            <div id="peopleMedia" class="muted">—</div>
          </div>
          <div>
            <h3>Creator affinity (top)</h3>
            <div id="peopleAffinity" class="muted">—</div>
          </div>
        </div>
        <div style="margin-top:18px;padding:14px;border:1px solid var(--border);border-radius:12px;background:var(--surface)">
          <h3 style="margin:0 0 6px">Multimodal lane — did the algo pick a real interest?</h3>
          <p class="muted" style="margin:0 0 10px">Interest chips above = what MIND thinks you like. Thumb grid = posters tagged <code>mm_ann</code> most often. Same visual theme ⇒ the lane is working.</p>
          <p id="peopleLaneMeta" class="muted" style="margin:0 0 10px">—</p>
          <div id="peopleLane" style="display:grid;grid-template-columns:repeat(auto-fill,minmax(140px,1fr));gap:10px"></div>
        </div>
        <div class="two" style="margin-top:16px">
          <div>
            <h3>Engagement (7d)</h3>
            <div id="peopleEng7d"></div>
          </div>
          <div>
            <h3>Deliveries by surface</h3>
            <div id="peopleDeliveries"></div>
          </div>
        </div>
        <h3 style="margin-top:16px">Recent events</h3>
        <div id="peopleRecent" class="muted" style="font-family:ui-monospace,monospace;font-size:12px;max-height:220px;overflow:auto"></div>
        <h3 style="margin-top:16px">Recent rank decisions</h3>
        <div id="peopleDecisions" class="muted"></div>
        <h3 style="margin-top:16px">Similar users (neighbors)</h3>
        <div id="peopleNeighbors" class="muted">—</div>
      </div>
    </section>

    <section class="panel" id="panel-arch">
      <div class="card">
        <h2>Request path (Matterya modules)</h2>
        <p class="muted">Handbook §3 redrawn onto the code that actually runs.</p>
        <div class="arch" style="margin-top:12px">
          <div class="box"><strong>Client</strong>iOS / web</div>
          <div class="box"><strong>API</strong>Express REST auth</div>
          <div class="box"><strong>Shelf</strong>shelf.service</div>
          <div class="box"><strong>Rank</strong>rank.service MMR</div>
          <div class="box"><strong>Gate</strong>eligibility.ts</div>
          <div class="box"><strong>Ledger</strong>reserveDeliveryBatch</div>
          <div class="box"><strong>CDN</strong>R2 signed media</div>
        </div>
        <h3>Async path</h3>
        <div class="arch">
          <div class="box"><strong>Events</strong>engagement ingest + Kafka</div>
          <div class="box"><strong>Features</strong>personality / affinity</div>
          <div class="box"><strong>Media</strong>transcripts → mind_content_features</div>
          <div class="box"><strong>Ops</strong>this /mind console</div>
        </div>
        <p class="muted" style="margin-top:12px">
          Masquerade uses <code>anonymous/*</code> schemas and never feeds Public preference vectors.
        </p>
      </div>
      <div class="card">
        <h2>Candidate lanes (§9)</h2>
        <p class="muted">Phase 1 multi-lane retrieval. ANN / collaborative sources are Phase 2+.</p>
        <div id="candLanes"></div>
        <h3>Live inventory (approx)</h3>
        <div id="candInv"></div>
        <p class="muted" id="candBudgets"></p>
      </div>
      <div class="card">
        <h2>Interest features (§8)</h2>
        <p class="muted">Online preference memory used by rank. Session embeddings / trained models are Phase 2+.</p>
        <div class="grid" id="interestStats"></div>
        <div id="interestSources" style="margin-top:12px"></div>
        <p class="muted" id="interestHits"></p>
      </div>
      <div class="card">
        <h2>Media understanding (§7)</h2>
        <p class="muted">Phase 2a: Groq transcripts → <code>mind_content_features</code>. Phase 2b: Voyage title ANN. Phase 4.v2: Sparks + image multimodal (<code>voyage-multimodal-3.5</code>).</p>
        <div class="grid" id="mediaStats"></div>
        <div id="mediaCatalog" style="margin-top:12px"></div>
        <p class="muted" id="mediaNote"></p>
      </div>
    </section>

    <section class="panel" id="panel-gaps">
      <div class="card">
        <h2>Gap matrix vs handbook</h2>
        <p class="muted"><span class="dot g"></span>shipped · <span class="dot a"></span>partial · <span class="dot m"></span>missing / roadmap</p>
        <table class="gap" id="gapTable">
          <thead><tr><th>§</th><th>Topic</th><th>Status</th><th>Matterya</th></tr></thead>
          <tbody></tbody>
        </table>
      </div>
    </section>

    <section class="panel" id="panel-masq">
      <div class="card">
        <h2>Canonical rooms</h2>
        <p class="muted">Duplicates (High Strangeness, confession, …) are merged into these active rooms.</p>
        <div id="rooms"></div>
      </div>
      <div class="card">
        <h2>Isolation proofs (handbook §6)</h2>
        <p id="isoNote" class="muted"></p>
        <span class="pill ok" id="isoPill">…</span>
        <div id="isoChecks" style="margin-top:14px"></div>
      </div>
    </section>

    <section class="panel" id="panel-docs">
      <div class="card">
        <h2>Documentation</h2>
        <p class="muted">Same files as <code>docs/mind/</code> in the repo — rendered here so you never hunt Downloads.</p>
        <div class="docnav" id="docNav"></div>
        <div id="docBody">Select a document…</div>
      </div>
    </section>

    <section class="panel" id="panel-roadmap">
      <div class="card">
        <h2>Roadmap</h2>
        <div class="grid">
          <div class="stat"><div class="n" style="font-size:1rem">Phase 0+1</div><div class="l">Audit · ledger · admin · REST meta</div><span class="pill ok">shipped</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 2a</div><div class="l">Transcript features live</div><span class="pill ok">shipped</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 2b</div><div class="l">Voyage title embeddings · pgvector ANN</div><span class="pill ok">phase2.v2</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 3a</div><div class="l">Cold-start priors · offline eval</div><span class="pill ok">phase3.v1</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 3b</div><div class="l">Controls · session · opportunity · logistic flag</div><span class="pill ok">phase4.v1</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 4</div><div class="l">Search · Guardian · people · world · insights</div><span class="pill ok">phase4.v1</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 4.v2</div><div class="l">Sparks + image multimodal ANN</div><span class="pill ok">phase4.v2</span></div>
          <div class="stat"><div class="n" style="font-size:1rem">Phase 5</div><div class="l">Scale after measured need (ADR 0004)</div><span class="pill">gated</span></div>
        </div>
      </div>
    </section>
  </main>

<script>
const GAPS = [
  ['1','Purpose / surfaces','shipped','Surface catalog + endpoints + ledger keys'],
  ['2','Invariants','shipped','At-most-once ledger; soft-recycle penalty; fail → cursor'],
  ['3','Architecture','shipped','This Architecture tab'],
  ['5','Events','shipped','Allowlist ingest + meta scrub + Kafka/PG'],
  ['6','Masquerade isolation','shipped','Live proofs + surface namespace guards'],
  ['7','Media understanding','shipped','2a features + 2b title ANN + 4.v2 Sparks+image multimodal'],
  ['8','Interest features','shipped','Personality + creator affinity + featureHits'],
  ['9','Candidates','shipped','Multi-lane + cold-start + opportunity + sparks_mm_thumb'],
  ['10','Rank + diversity','shipped','MMR + session + controls + logistic + mm_ann (Sparks+Home)'],
  ['11','Exposure ledger','shipped','feed_video_delivery on all For You surfaces'],
  ['12','Search / world','shipped','GET /v1/search hybrid+rerank · /v1/world/country'],
  ['13','Guardian','shipped','/mind Guardian panel + report/mod queues'],
  ['14','Ads / economy','partial','Insights ads+host; auction scaffold (MIND_ADS_AUCTION off); withdrawals gated'],
  ['15','GraphQL FeedItem','missing','REST (ADR 0002)'],
  ['18','ML evaluation','partial','offline-eval + fit-ranker stub; flag default off'],
  ['19','Observability','shipped','Live events, decisions, ledger, seed, guardian'],
];

function $(id){ return document.getElementById(id); }
function fmt(n){ return (n??0).toLocaleString(); }

document.querySelectorAll('.tab').forEach(btn => {
  btn.addEventListener('click', () => {
    document.querySelectorAll('.tab').forEach(b => b.classList.remove('active'));
    document.querySelectorAll('.panel').forEach(p => p.classList.remove('active'));
    btn.classList.add('active');
    $('panel-' + btn.dataset.tab).classList.add('active');
    if (btn.dataset.tab === 'people' && !$('peopleHits').dataset.loaded) {
      void searchPeople('');
    }
    if (btn.dataset.tab === 'users' && !$('usersChart').dataset.loaded) {
      void generateUsersReport();
    }
  });
});

function fmtWhen(iso){
  if (!iso) return '—';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return String(iso);
  return d.toLocaleString(undefined, { year:'numeric', month:'short', day:'numeric', hour:'2-digit', minute:'2-digit' });
}

async function generateUsersReport(){
  const period = ($('usersPeriod')?.value || '30d');
  $('usersError').style.display = 'none';
  $('usersError').textContent = '';
  $('usersMeta').textContent = 'Generating…';
  $('usersChart').innerHTML = '<p class="muted">Loading chart…</p>';
  $('usersTableWrap').innerHTML = '';
  try {
    const res = await fetch('/mind/api/users/report?period=' + encodeURIComponent(period), { credentials:'same-origin' });
    if (res.status === 401) { location.reload(); return; }
    const data = await res.json();
    if (!data.ok || !data.report) {
      $('usersError').textContent = data.error || 'failed';
      $('usersError').style.display = 'block';
      $('usersMeta').textContent = '';
      $('usersChart').innerHTML = '';
      return;
    }
    const r = data.report;
    $('usersChart').dataset.loaded = '1';
    let meta = 'Total in period: <strong>' + fmt(r.total) + '</strong>';
    if (r.from) meta += ' · from ' + esc(fmtWhen(r.from));
    meta += ' · to ' + esc(fmtWhen(r.to));
    $('usersMeta').innerHTML = meta;

    const days = r.by_day || [];
    if (!days.length) {
      $('usersChart').innerHTML = '<p class="muted">No signup days in this period.</p>';
    } else {
      const max = Math.max(1, ...days.map(d => Number(d.count) || 0));
      $('usersChart').innerHTML =
        '<div class="mark" style="margin-top:8px">Signups per day</div>'
        + '<div class="bar-chart">'
        + days.map(d => {
            const n = Number(d.count) || 0;
            const h = n <= 0 ? 2 : Math.max(4, Math.round((n / max) * 100));
            const label = String(d.date || '').length >= 10 ? String(d.date).slice(5) : String(d.date || '');
            return '<div class="bar-col" title="'+esc(d.date)+': '+n+'">'
              + '<div class="v">'+(n || '')+'</div>'
              + '<div class="b" style="height:'+h+'%"></div>'
              + '<div class="d">'+esc(label)+'</div>'
              + '</div>';
          }).join('')
        + '</div>';
    }

    const users = r.users || [];
    if (!users.length) {
      $('usersTableWrap').innerHTML = '<p class="muted">No users in this period.</p>';
    } else {
      let html = '<table class="users"><thead><tr>'
        + '<th>Created</th><th>Email</th><th>Name</th><th>Country</th><th>Birthdate</th>'
        + '</tr></thead><tbody>';
      html += users.map(u =>
        '<tr>'
        + '<td>'+esc(fmtWhen(u.created_at))+'</td>'
        + '<td class="mono">'+esc(u.email || '—')+'</td>'
        + '<td>'+esc(u.display_name || u.username || '—')+'</td>'
        + '<td>'+esc(u.country_name || '—')+'</td>'
        + '<td>'+esc(u.birthdate || '—')+'</td>'
        + '</tr>'
      ).join('');
      html += '</tbody></table>';
      html += '<p class="muted">Showing all '+fmt(users.length)+' users.</p>';
      $('usersTableWrap').innerHTML = html;
    }
  } catch (err) {
    $('usersError').textContent = err?.message || 'failed';
    $('usersError').style.display = 'block';
    $('usersMeta').textContent = '';
    $('usersChart').innerHTML = '';
  }
}

$('usersReportBtn')?.addEventListener('click', () => void generateUsersReport());
$('usersPeriod')?.addEventListener('change', () => void generateUsersReport());

function chipList(items, empty){
  if (!items || !items.length) return '<p class="muted">'+(empty||'None yet')+'</p>';
  return items.map(it => {
    const label = it.key || it.name || it.type || it.surface || '?';
    const score = it.score != null ? it.score : (it.count != null ? it.count : '');
    return '<div class="room"><span><strong>'+esc(label)+'</strong></span><span class="pill">'+esc(String(score))+'</span></div>';
  }).join('');
}
function esc(s){
  return String(s||'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;');
}

async function searchPeople(q){
  $('peopleHits').innerHTML = '<p class="muted">Loading…</p>';
  const url = '/mind/api/people' + (q ? ('?q='+encodeURIComponent(q)) : '');
  const res = await fetch(url, { credentials:'same-origin' });
  if (res.status === 401) { location.reload(); return; }
  const data = await res.json();
  if (!data.ok) { $('peopleHits').innerHTML = '<p class="err">'+(data.error||'failed')+'</p>'; return; }
  $('peopleHits').dataset.loaded = '1';
  const hits = data.people || [];
  if (!hits.length) { $('peopleHits').innerHTML = '<p class="muted">No people matched.</p>'; return; }
  $('peopleHits').innerHTML = hits.map(h =>
    '<button type="button" class="room people-hit" data-id="'+esc(h.userId)+'" style="width:100%;text-align:left;cursor:pointer;margin:0 0 8px;border:1px solid var(--border);background:var(--surface)" title="Open dossier + multimodal thumb lane">'
    + '<span><strong>'+esc(h.displayName)+'</strong>'
    + (h.username ? ' <span class="muted">@'+esc(h.username)+'</span>' : '')
    + '<br/><span class="muted">'+(h.countryName||h.countryCode||'')+' · events7d '+fmt(h.events7d)+' · creators '+fmt(h.affinityCreators)+'</span></span>'
    + '<span class="pill">Open</span></button>'
  ).join('');
  document.querySelectorAll('.people-hit').forEach(btn => {
    btn.addEventListener('click', () => void openPerson(btn.dataset.id));
  });
}

async function openPerson(id){
  $('peopleDossier').style.display = 'block';
  $('peopleHead').innerHTML = '<p class="muted">Loading dossier…</p>';
  const res = await fetch('/mind/api/people/'+encodeURIComponent(id), { credentials:'same-origin' });
  if (res.status === 401) { location.reload(); return; }
  const data = await res.json();
  if (!data.ok || !data.dossier) {
    $('peopleHead').innerHTML = '<p class="err">'+(data.error||'not found')+'</p>';
    return;
  }
  const d = data.dossier;
  const p = d.profile || {};
  const s = d.social || {};
  const i = d.interests || {};
  $('peopleHead').innerHTML =
    '<div style="display:flex;gap:14px;align-items:flex-start;flex-wrap:wrap">'
    + (p.avatarUrl ? '<img src="'+esc(p.avatarUrl)+'" alt="" width="64" height="64" style="border-radius:50%;object-fit:cover;border:1px solid var(--border)"/>' : '')
    + '<div><div class="mark">Real user dossier</div>'
    + '<h2 style="margin:6px 0 4px">'+esc(p.displayName)+'</h2>'
    + '<p class="muted" style="margin:0">@'+esc(p.username||'—')
    + (p.email ? ' · '+esc(p.email) : '')
    + '<br/>'+esc([p.cityName, p.countryName||p.countryCode].filter(Boolean).join(', '))
    + '<br/><code style="font-size:11px">'+esc(p.userId)+'</code>'
    + (d.summary && d.summary.coldStart ? ' · <span class="pill">cold start</span>' : ' · <span class="pill ok">warm</span>')
    + '</p>'
    + (p.bio ? '<p style="margin:8px 0 0">'+esc(p.bio)+'</p>' : '')
    + '</div></div>';
  $('peopleStats').innerHTML = [
    ['Following', s.following],
    ['Followers', s.followers],
    ['Posts', s.posts],
    ['Sparks', s.sparks],
    ['Videos', s.videos],
    ['Interest events', i.eventsCounted],
    ['Feature dims', i.featureVectorDims],
    ['Creators liked', (d.creatorAffinity||[]).length],
  ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');
  const likes = d.actualLikesReport || {};
  const methodLabel = likes.method === 'clusters+llm'
    ? ('SpaceXAI brief · '+(likes.model||'grok')+' · '+fmt(likes.clusterCount||0)+' clusters · '+fmt(likes.embeddedPosts||0)+' embedded')
    : likes.method === 'clusters-only'
      ? ('Voyage clusters only · '+fmt(likes.clusterCount||0)+' clusters')
      : likes.method === 'heuristic'
        ? 'Heuristic fallback'
        : '';
  $('peopleLikesSummary').innerHTML =
    esc(likes.summaryLine || 'No engagement report.')
    + (methodLabel ? ('<br/><span class="pill" style="margin-top:6px;display:inline-block">'+esc(methodLabel)+'</span>') : '');
  $('peopleLikesReport').textContent = likes.text || 'No positive engagement in window.';
  const copyBtn = $('peopleLikesCopy');
  if (copyBtn) {
    copyBtn.onclick = async () => {
      try {
        await navigator.clipboard.writeText(likes.text || '');
        copyBtn.textContent = 'Copied';
        setTimeout(() => { copyBtn.textContent = 'Copy report'; }, 1500);
      } catch (_) {
        copyBtn.textContent = 'Copy failed';
      }
    };
  }
  $('peopleHubs').innerHTML = chipList(i.hubs, 'No hub bubbles yet');
  $('peopleCountries').innerHTML = chipList(i.countries, 'No country affinity yet');
  $('peopleMedia').innerHTML = chipList(i.media, 'No media affinity yet');
  $('peopleAffinity').innerHTML = (d.creatorAffinity||[]).length
    ? d.creatorAffinity.slice(0,24).map(a =>
        '<div class="room"><span><strong>'+esc(a.name)+'</strong>'
        +(a.username?' <span class="muted">@'+esc(a.username)+'</span>':'')
        +'<br/><span class="muted">+'+fmt(a.positives)+' / −'+fmt(a.negatives)+'</span></span>'
        +'<span class="pill">'+esc(String(Math.round(a.score*100)/100))+'</span></div>'
      ).join('')
    : '<p class="muted">No creator affinity yet</p>';
  $('peopleEng7d').innerHTML = chipList((d.engagement7d||[]).map(e => ({key:e.type, score:e.count})), 'No events in 7d');
  $('peopleDeliveries').innerHTML = chipList((d.deliveriesBySurface||[]).map(e => ({key:e.surface, score:e.count})), 'No deliveries');
  $('peopleRecent').innerHTML = (d.recentEvents||[]).slice(0,30).map(e =>
    esc((e.at||'').toString().slice(0,19).replace('T',' '))+'  '+esc(e.type)
    +(e.hubSlug?' · '+esc(e.hubSlug):'')
    +(e.surface?' · '+esc(e.surface):'')
    +(e.contentId?' · '+esc(String(e.contentId).slice(0,8)):'')
  ).join('<br/>') || '—';
  const lane = d.multimodalLane || {};
  const lanePosts = lane.posts || [];
  $('peopleLaneMeta').innerHTML = lanePosts.length
    ? ('Last '+fmt(lane.windowHours)+'h · '+fmt(lane.decisionRows)+' decisions · '
      +fmt(lane.mmTaggedItems)+' mm_ann tags · '
      +fmt(lane.uniqueAuthors||0)+' creators · '
      +(lane.captionCloneGroups?('<span class="pill">'+fmt(lane.captionCloneGroups)+' caption-clone groups</span> · '):'')
      +'top '+fmt(lanePosts.length)
      +(lane.annQuery ? ('<br/><strong>Voyage query:</strong> <code style="font-size:11px">'+esc(lane.annQuery)+'</code>')
        : '<br/><span class="muted">Voyage query not logged on these rows yet — scroll Sparks after deploy to refresh.</span>'))
    : 'No mm_ann-tagged posts in recent decisions for this user yet — open Sparks/Feed logged-in, then refresh.';
  $('peopleLane').innerHTML = lanePosts.length
    ? lanePosts.map(p =>
        '<div class="room" style="padding:0;overflow:hidden;display:flex;flex-direction:column'
        + (p.captionClone ? ';outline:2px solid #c48a3a' : '')
        + '">'
        + (p.thumbUrl
          ? '<img src="'+esc(p.thumbUrl)+'" alt="" loading="lazy" style="width:100%;aspect-ratio:9/16;object-fit:cover;background:#111;display:block"/>'
          : '<div style="width:100%;aspect-ratio:9/16;background:#1a1a1a;display:flex;align-items:center;justify-content:center;color:#666;font-size:12px">no thumb</div>')
        + '<div style="padding:8px 10px;flex:1">'
        + '<div style="font-size:12px;font-weight:600;line-height:1.3;max-height:2.6em;overflow:hidden">'+esc(p.title||'')+'</div>'
        + '<div class="muted" style="font-size:11px;margin-top:2px">@'+esc(p.authorUsername||p.authorName||'unknown')
        + (p.captionClone ? ' · <span class="pill">clone caption</span>' : '')
        + '</div>'
        + (p.bodyPreview ? '<div class="muted" style="font-size:11px;margin-top:4px;max-height:2.4em;overflow:hidden">'+esc(p.bodyPreview)+'</div>' : '')
        + '<div class="muted" style="font-size:10px;margin-top:6px">'
        + '<span class="pill">x'+fmt(p.hits)+'</span> '
        + esc((p.surfaces||[]).join(', '))
        + (p.mediaType ? ' · '+esc(p.mediaType) : '')
        + '<br/><code style="font-size:9px">'+esc(String(p.postId||'').slice(0,8))+'...</code>'
        + '</div></div></div>'
      ).join('')
    : '<p class="muted" style="grid-column:1/-1">Lane empty</p>';
  $('peopleDecisions').innerHTML = (d.recentDecisions||[]).length
    ? d.recentDecisions.map(x =>
        '<div class="room"><span><strong>'+esc(x.surface)+'</strong><br/><span class="muted">'
        +esc((x.at||'').toString().slice(0,19).replace('T',' '))
        +' · served '+fmt(x.served)+' · '+fmt(x.latencyMs)+'ms'
        +(x.annHits!=null?' · annHits '+fmt(x.annHits):'')
        +(x.mmAnnHits!=null?' · mmAnn '+fmt(x.mmAnnHits):'')
        +(x.topicHits!=null?' · topics '+fmt(x.topicHits):'')
        +'</span></span><span class="pill">'+esc(x.policy||'')+'</span></div>'
      ).join('')
    : '<p class="muted">No decisions logged for this user</p>';
  $('peopleNeighbors').innerHTML = (d.neighbors||[]).length
    ? d.neighbors.map(n =>
        '<div class="room"><span><strong>'+esc(n.name)+'</strong>'
        +(n.username?' <span class="muted">@'+esc(n.username)+'</span>':'')
        +'</span><span class="pill">d='+esc(String(Math.round(n.distance*1000)/1000))+'</span></div>'
      ).join('')
    : '<p class="muted">No KNN neighbors yet</p>';
  $('peopleDossier').scrollIntoView({ behavior:'smooth', block:'start' });
  // Jump eyes to the thumb grid once chips + lane are painted.
  setTimeout(() => { $('peopleLane')?.scrollIntoView({ behavior:'smooth', block:'center' }); }, 250);
}

$('peopleSearchBtn')?.addEventListener('click', () => void searchPeople($('peopleQ').value.trim()));
$('peopleActiveBtn')?.addEventListener('click', () => { $('peopleQ').value=''; void searchPeople(''); });
$('peopleQ')?.addEventListener('keydown', (ev) => {
  if (ev.key === 'Enter') { ev.preventDefault(); void searchPeople($('peopleQ').value.trim()); }
});

const gapBody = document.querySelector('#gapTable tbody');
GAPS.forEach(([sec, topic, st, where]) => {
  const cls = st === 'shipped' ? 'g' : st === 'partial' ? 'a' : 'm';
  const tr = document.createElement('tr');
  tr.innerHTML = '<td>'+sec+'</td><td>'+topic+'</td><td><span class="dot '+cls+'"></span>'+st+'</td><td>'+where+'</td>';
  gapBody.appendChild(tr);
});

async function loadDoc(slug, btn){
  document.querySelectorAll('#docNav button').forEach(b => b.classList.remove('active'));
  if (btn) btn.classList.add('active');
  $('docBody').textContent = 'Loading…';
  const res = await fetch('/mind/api/docs/' + slug, { credentials:'same-origin' });
  const data = await res.json();
  if (!data.ok) { $('docBody').textContent = data.error || 'Failed'; return; }
  $('docBody').innerHTML = data.html;
}

async function refreshOrganism(){
  const el = $('organismVitals');
  if (!el) return;
  try {
    const res = await fetch('/mind/api/organism?hours=24', { credentials:'same-origin' });
    if (!res.ok) { el.textContent = 'Organism unavailable ('+res.status+')'; return; }
    const data = await res.json();
    const v = data.vitals || {};
    const t = v.tissue || {};
    const b = v.bubble || {};
    const cells = (v.cell && v.cell.bySurface) || [];
    const echo = b.topAuthorShare24h == null ? '—' : (Math.round(b.topAuthorShare24h*1000)/10)+'% top-author';
    const off = t.officialCompletionApprox == null ? '—' : (Math.round(t.officialCompletionApprox*1000)/10)+'%';
    el.innerHTML =
      '<div class="grid" style="margin:0 0 10px">'
      + '<div class="stat"><div class="n">'+fmt(t.deliveries24h)+'</div><div class="l">Tissue deliveries 24h</div></div>'
      + '<div class="stat"><div class="n">'+fmt(t.uniqueViewers24h)+'</div><div class="l">Unique viewers 24h</div></div>'
      + '<div class="stat"><div class="n">'+off+'</div><div class="l">Official completion</div></div>'
      + '<div class="stat"><div class="n">'+echo+'</div><div class="l">Echo proxy</div></div>'
      + '<div class="stat"><div class="n">'+(Math.round((t.bridgingExploreSlotsTarget||0.12)*100))+'%</div><div class="l">Explore ε target</div></div>'
      + '</div>'
      + '<p class="muted">Cells: '+(cells.map(c => c.surface+' '+fmt(c.deliveries24h)).join(' · ') || 'none')+'</p>'
      + '<p class="muted">User sample: '+((v.userSample&&v.userSample.recentUserIds)||[]).slice(0,6).map(id => '<code>'+id.slice(0,8)+'</code>').join(' ')||'—'+'</p>';
  } catch (e) {
    el.textContent = 'Organism refresh failed';
  }
}

async function refresh(){
  try {
    const res = await fetch('/mind/api/status', { credentials:'same-origin' });
    if (res.status === 401) { location.reload(); return; }
    const s = await res.json();
    if (!s.ok) return;
    void refreshOrganism();

    $('policyPill').textContent = s.policyVersion;
    const led = s.flags.mindLedgerEnabled;
    $('ledgerFlag').textContent = led ? 'ledger ON' : 'ledger OFF';
    $('ledgerFlag').className = 'pill ' + (led ? 'ok' : 'warn');

    const purpose = s.purpose || {};
    if (purpose.blurb) $('purposeBlurb').textContent = purpose.blurb;
    $('surfaceCatalog').innerHTML = (purpose.surfaces||[]).map(surf =>
      '<div class="room" style="align-items:flex-start">'
      + '<span><strong>'+surf.label+'</strong> <span class="pill">'+surf.namespace+'</span><br/>'
      + '<span class="muted">'+surf.purpose+'</span><br/>'
      + '<span class="muted"><code>'+surf.http+'</code>'
      + (surf.ledgerSurface ? ' · ledger <code>'+surf.ledgerSurface+'</code>' : ' · no ledger')
      + ' · '+surf.client+'</span></span></div>'
    ).join('') || '<p class="muted">No surfaces.</p>';

    const eng = s.engagement || {};
    const dec = s.decisions || {};
    $('overviewStats').innerHTML = [
      ['Deliveries', s.ledger.deliveries],
      ['Deliveries 24h', s.ledger.deliveries24h],
      ['Events / hour', eng.events1h],
      ['Events 24h', eng.events24h],
      ['Positives / hour', eng.positives1h],
      ['Negatives / hour', eng.negatives1h],
      ['Decisions 24h', dec.count24h],
      ['Masquerade posts', s.masquerade.posts],
      ['R2 media posts', s.masquerade.r2media],
      ['Gap shipped', s.gapSummary.shipped],
    ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');

    $('liveStats').innerHTML = $('overviewStats').innerHTML;

    $('surfaceTable').innerHTML = (s.ledger.bySurface||[]).map(r =>
      '<div class="room"><span>'+r.surface+'</span><strong>'+fmt(r.n)+'</strong></div>'
    ).join('') || '<p class="muted">No ledger rows yet.</p>';

    const maxEv = Math.max(1, ...((eng.byType1h||[]).map(x => x.n)));
    $('eventTypes').innerHTML = (eng.byType1h||[]).length
      ? (eng.byType1h||[]).map(r => {
          const pct = Math.round(100 * r.n / maxEv);
          return '<div class="room"><span style="min-width:0;flex:1">'+r.type.replace('Engagement','')+'</span><strong>'+fmt(r.n)+'</strong></div>'
            + '<div class="bar" style="margin:2px 0 8px"><i style="width:'+pct+'%"></i></div>';
        }).join('')
        + '<p class="muted" style="margin-top:8px">Allowlist size: '+fmt(eng.allowlistSize||0)+' client types</p>'
      : '<p class="muted">No engagement in the last hour.</p>';

    $('decisions').innerHTML = (dec.recent||[]).length
      ? (dec.recent||[]).map(r =>
          '<div class="room"><span><strong>'+r.surface+'</strong> · '+r.policy+' · '+r.latencyMs+'ms</span><strong>'+fmt(r.served)+'</strong></div>'
        ).join('')
        + '<p class="muted" style="margin-top:8px">24h decisions: '+fmt(dec.count24h||0)+'</p>'
      : '<p class="muted">No rank decisions logged yet (ranker writes when candidates are scored).</p>';

    const g = s.guardian || {};
    if ($('guardianStats')) {
      $('guardianStats').innerHTML = [
        ['Open post reports', g.openPostReports],
        ['Open comment reports', g.openCommentReports],
        ['Mod review/held (14d)', g.moderationReviewHeld],
      ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');
      $('guardianQueue').innerHTML = (g.recentQueue||[]).length
        ? (g.recentQueue||[]).slice(0,8).map(q =>
            '<div class="room"><span><strong>'+esc(q.entityType)+'</strong> · '+esc(q.decision)
            + (q.servingStatus ? ' · '+esc(q.servingStatus) : '')
            + '<br/><span class="muted">'+esc(q.excerpt||q.entityId)+'</span></span></div>'
          ).join('')
        : '<p class="muted">Queue empty or unavailable.</p>';
      $('guardianNote').textContent = g.policyNote || '';
    }

    const fl = s.flags || {};
    $('ledgerFlag').title = [
      'session=' + !!fl.mindSessionFeatures,
      'opportunity=' + !!fl.mindOpportunity,
      'trained=' + !!fl.mindTrainedRanker,
      'hybridSearch=' + !!fl.mindHybridSearch,
      'rerank=' + !!fl.mindRerank,
    ].join(' · ');

    const seed = s.seed || {};
    if (!seed.available) {
      $('seedMeta').textContent = 'Local seed log not on this host (normal on Render).';
      $('seedBar').style.width = '0%';
      $('seedLine').textContent = '';
    } else {
      const pct = seed.total ? Math.min(100, Math.round(100 * (seed.done||0) / seed.total)) : 0;
      $('seedMeta').textContent = 'Phase: ' + (seed.phase||'?') + ' · pid ' + (seed.pidAlive ? 'alive' : 'stopped/unknown');
      $('seedBar').style.width = pct + '%';
      $('seedLine').textContent = seed.progressLine || '';
    }

    $('liveLog').textContent = (s.recent||[]).map(r => r.at + '  [' + r.kind + ']  ' + r.text).join('\\n') || 'No recent deliveries.';

    $('rooms').innerHTML = (s.masquerade.rooms||[]).map(r =>
      '<div class="room"><span><strong>'+r.title+'</strong> <span class="muted">'+r.slug+'</span></span><strong>'+fmt(r.posts)+'</strong></div>'
    ).join('') || '<p class="muted">No active rooms.</p>';

    const iso = s.masquerade.isolation || {};
    $('isoNote').textContent = iso.note || '';
    const overall = iso.overall || 'warn';
    $('isoPill').textContent = 'isolation ' + overall;
    $('isoPill').className = 'pill ' + (overall === 'pass' ? 'ok' : overall === 'fail' ? 'bad' : 'warn');
    $('isoChecks').innerHTML = (iso.checks || []).map(c => {
      const cls = c.status === 'pass' ? 'ok' : c.status === 'fail' ? 'bad' : 'warn';
      return '<div class="room"><span><span class="pill '+cls+'">'+c.status+'</span> <strong>'+c.label+'</strong><br/><span class="muted">'+c.detail+'</span></span></div>';
    }).join('') || '<p class="muted">No checks returned.</p>';

    const cand = s.candidates || {};
    $('candLanes').innerHTML = (cand.lanes||[]).map(l =>
      '<div class="room"><span><strong>'+l.label+'</strong><br/><span class="muted">'+l.description+'</span></span><span class="pill">'+l.surface+'</span></div>'
    ).join('') || '<p class="muted">No lanes.</p>';
    $('candInv').innerHTML = (cand.inventory||[]).map(r =>
      '<div class="room"><span>'+r.lane+'</span><strong>'+fmt(r.n)+'</strong></div>'
    ).join('') || '<p class="muted">Inventory probe unavailable.</p>';
    const b = cand.budgets || {};
    $('candBudgets').textContent = b.homeRawPool
      ? 'Budgets: home pool '+b.homeRawPool+' · hubs pool '+b.hubsRawPool+' · masquerade window '+b.masqueradeHotWindow+' · page ~'+b.servePage
      : '';

    const interest = s.interest || {};
    $('interestStats').innerHTML = [
      ['Personality rows', interest.personalityRows],
      ['Personality warm', interest.personalityWarm],
      ['Creator affinity rows', interest.creatorAffinityRows],
      ['Item stats rows', interest.itemStatsRows],
    ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');
    $('interestSources').innerHTML = (interest.sources||[]).map(src =>
      '<div class="room"><span><strong>'+src.label+'</strong><br/><span class="muted"><code>'+src.table+'</code> · '+src.usedBy+'</span></span></div>'
    ).join('');
    const rh = interest.recentHits || {};
    $('interestHits').textContent = rh.sample
      ? 'Last '+fmt(rh.sample)+' decisions: affinity hit '+fmt(rh.withAffinity)+' · personality hit '+fmt(rh.withPersonality)
      : 'No recent decision featureHits yet (fills as rank runs after deploy).';

    const media = s.mediaUnderstanding || {};
    const tBy = {};
    (media.transcripts||[]).forEach(r => { tBy[r.status] = r.n; });
    $('mediaStats').innerHTML = [
      ['Features', media.features],
      ['Ready+features', media.readyWithFeatures],
      ['Transcript ready', tBy.ready||0],
      ['Transcript pending', tBy.pending||0],
      ['Skipped', tBy.skipped||0],
      ['Failed', tBy.failed||0],
    ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');
    $('mediaCatalog').innerHTML = (media.catalog||[]).map(c =>
      '<div class="room"><span><strong>'+c.label+'</strong><br/><span class="muted">'+c.description+'</span></span><span class="pill">'+c.id+'</span></div>'
    ).join('') || '<p class="muted">No feature catalog.</p>';
    $('mediaNote').textContent =
      'pipeline '+ (media.pipelineVersion||'?')
      + ' · features ' + (media.enabled ? 'ON' : 'OFF')
      + ' · Groq ' + (media.groqConfigured ? 'configured' : 'missing key')
      + ' · missing transcript = UNKNOWN (never demoted)';

    const emb = s.embeddings || {};
    const mm = s.multimodal || {};
    const flags = s.flags || {};
    $('mediaStats').innerHTML += [
      ['Embed rows', emb.rows],
      ['Embed dims', emb.dims],
      ['MM rows', mm.rows],
      ['MM eligible', mm.sparksEligible],
      ['MM video', mm.videoRows],
      ['MM images', mm.imageRows],
    ].map(([l,n]) => '<div class="stat"><div class="n">'+fmt(n)+'</div><div class="l">'+l+'</div></div>').join('');
    const rr = s.rerank || {};
    $('mediaNote').textContent +=
      ' · Voyage ' + (emb.configured ? (emb.model||'ok') : 'missing key')
      + ' · embed rows ' + fmt(emb.rows)
      + ' · ' + (emb.enabled ? 'ANN ON' : 'ANN OFF')
      + ' · rerank ' + (rr.enabled ? ('ON · ' + (rr.model||'ok')) : 'OFF')
      + ' · Sparks+image mm ' + (flags.mindMultimodal ? 'ON' : 'OFF')
      + ' · ' + (mm.model || 'voyage-multimodal-3.5')
      + ' · mm ' + fmt(mm.rows) + '/' + fmt(mm.sparksEligible)
      + ' (video ' + fmt(mm.videoRows) + '/' + fmt(mm.videoEligible)
      + ' · image ' + fmt(mm.imageRows) + '/' + fmt(mm.imageEligible) + ')'
      + ' · cron POST /cron/mind-multimodal';

    if (!$('docNav').dataset.ready) {
      $('docNav').dataset.ready = '1';
      (s.docs||[]).forEach((d,i) => {
        const b = document.createElement('button');
        b.type = 'button';
        b.textContent = d.title;
        b.addEventListener('click', () => loadDoc(d.slug, b));
        $('docNav').appendChild(b);
        if (i === 0) loadDoc(d.slug, b);
      });
    }
  } catch (e) {
    console.warn(e);
  }
}

refresh();
// 15s — status API also caches ~20s; tighter polls burned Supabase Disk IO.
setInterval(refresh, 15000);
</script>
</body>
</html>`;
}

export async function handleMindGet(req: Request, res: Response): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(200).type('html').send(loginHtml());
    return;
  }
  res.status(200).type('html').send(mindHtml());
}

export const handleMindLogin = handleOpsLogin;

export function handleMindLogout(_req: Request, res: Response): void {
  res.setHeader(
    'Set-Cookie',
    'matterya_pipeline_auth=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0'
  );
  res.redirect(302, '/mind');
}

export async function handleMindStatus(req: Request, res: Response): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const status = await getMindStatus();
    res.json(status);
  } catch (err: any) {
    res.status(500).json({ ok: false, error: err?.message ?? 'status_failed' });
  }
}

/** GET /mind/api/organism?hours=24 — living Feed vitals (user→bubble→cell→tissue). */
export async function handleMindOrganism(
  req: Request,
  res: Response,
): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const hoursRaw = Number(req.query.hours);
    const hours = Number.isFinite(hoursRaw) ? hoursRaw : 24;
    const { loadOrganismVitals } = await import(
      '../recommendation/mind-organism.js'
    );
    const vitals = await loadOrganismVitals(hours);
    res.json({ ok: true, vitals });
  } catch (err: any) {
    console.error('[mind/organism]', err?.message ?? err);
    res.status(500).json({ ok: false, error: err?.message ?? 'organism_failed' });
  }
}

export async function handleMindDoc(req: Request, res: Response): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  const slug = String(req.params.slug || '');
  const md = readMindDoc(slug);
  if (!md) {
    res.status(404).json({ ok: false, error: 'not_found' });
    return;
  }
  res.json({ ok: true, slug, html: mdToSafeHtml(md) });
}

export async function handleMindStream(req: Request, res: Response): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  res.setHeader('Content-Type', 'text/event-stream');
  res.setHeader('Cache-Control', 'no-cache');
  res.setHeader('Connection', 'keep-alive');
  res.flushHeaders?.();

  let alive = true;
  req.on('close', () => {
    alive = false;
  });

  const tick = async () => {
    if (!alive) return;
    try {
      const status = await getMindStatus();
      res.write(`data: ${JSON.stringify({ at: status.at, seed: status.seed, ledger: status.ledger.deliveries24h })}\n\n`);
    } catch {
      res.write(`data: ${JSON.stringify({ error: 'tick_failed' })}\n\n`);
    }
  };

  await tick();
  const iv = setInterval(() => {
    void tick();
  }, 8000);
  req.on('close', () => clearInterval(iv));
}

/** GET /mind/api/users/report?period=7d|30d|90d|365d|all — new signups chart + table (Ops). */
export async function handleMindUsersReport(
  req: Request,
  res: Response
): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const report = await getNewUsersReport(req.query.period);
    res.json({ ok: true, report });
  } catch (err: any) {
    console.error('[mind/users/report]', err?.message ?? err);
    res.status(500).json({ ok: false, error: err?.message ?? 'users_report_failed' });
  }
}

/** GET /mind/api/people?q= — search real users (Ops). */
export async function handleMindPeopleSearch(
  req: Request,
  res: Response
): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const q = typeof req.query.q === 'string' ? req.query.q : '';
    const people = await searchPeople(q, 24);
    res.json({ ok: true, people });
  } catch (err: any) {
    console.error('[mind/people]', err?.message ?? err);
    res.status(500).json({ ok: false, error: err?.message ?? 'people_search_failed' });
  }
}

/** GET /mind/api/people/:userId — full interest dossier (Ops). */
export async function handleMindPersonDossier(
  req: Request,
  res: Response
): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const userId = String(req.params.userId || '').trim();
    const dossier = await getUserDossier(userId);
    if (!dossier) {
      res.status(404).json({ ok: false, error: 'not_found' });
      return;
    }
    res.json({ ok: true, dossier });
  } catch (err: any) {
    console.error('[mind/people/:id]', err?.message ?? err);
    res.status(500).json({ ok: false, error: err?.message ?? 'dossier_failed' });
  }
}

/**
 * POST /mind/api/push/refire-unread-messages
 * Re-send APNs for unread type=message notification rows (no new DB rows).
 * Body optional: { sinceHours?: number, dryRun?: boolean, userIds?: string[] }
 * Used after presence/notify outage left HNY DMs in-app but without push.
 */
export async function handleMindRefireUnreadMessagePush(
  req: Request,
  res: Response
): Promise<void> {
  if (!hasOpsAccess(req)) {
    res.status(401).json({ ok: false, error: 'unauthorized' });
    return;
  }
  try {
    const { pool } = await import('../db.js');
    const { ApnsService } = await import('../push/apns.service.js');
    const {
      ensureMatteryaOfficialUser,
      HAPPY_NEW_YEAR_2027_MESSAGE,
    } = await import('../matterya-official.js');

    const body = (req.body ?? {}) as {
      sinceHours?: number;
      dryRun?: boolean;
      userIds?: string[];
    };
    const sinceHours = Math.min(Math.max(Number(body.sinceHours) || 48, 1), 168);
    const dryRun = body.dryRun === true;
    const filterIds = Array.isArray(body.userIds)
      ? body.userIds.map((id) => String(id).trim()).filter(Boolean)
      : [];

    const officialId = await ensureMatteryaOfficialUser();
    const apns = new ApnsService();
    if (!apns.isConfigured()) {
      res.status(503).json({ ok: false, error: 'apns_not_configured' });
      return;
    }

    const { rows } = await pool.query<{
      user_id: string;
      conversation_id: string;
      email: string | null;
      username: string | null;
      has_token: boolean;
    }>(
      `
      select n.user_id::text as user_id,
             n.entity_id::text as conversation_id,
             p.email,
             p.username,
             exists(
               select 1 from public.ios_device_tokens t where t.user_id = n.user_id
             ) as has_token
      from public.notifications n
      left join public.profiles p on p.user_id = n.user_id
      where n.type = 'message'
        and n.read_at is null
        and n.actor_id = $1::uuid
        and n.created_at > now() - ($2::int * interval '1 hour')
        and ($3::uuid[] is null or n.user_id = any($3::uuid[]))
      order by n.created_at asc
      `,
      [officialId, sinceHours, filterIds.length ? filterIds : null]
    );

    const preview = HAPPY_NEW_YEAR_2027_MESSAGE.replace(/\*\*/g, '')
      .split('\n')
      .map((l) => l.trim())
      .filter(Boolean)
      .slice(0, 2)
      .join(' ');

    const results: Array<Record<string, unknown>> = [];
    for (const row of rows) {
      if (!row.has_token) {
        results.push({
          userId: row.user_id,
          email: row.email,
          username: row.username,
          conversationId: row.conversation_id,
          skipped: 'no_token',
        });
        continue;
      }
      if (dryRun) {
        results.push({
          userId: row.user_id,
          email: row.email,
          username: row.username,
          conversationId: row.conversation_id,
          dryRun: true,
        });
        continue;
      }
      const send = await apns.sendToUser(row.user_id, {
        title: 'Matterya',
        body: preview || 'Happy New Year!',
        data: { type: 'message', conversationId: row.conversation_id },
      });
      results.push({
        userId: row.user_id,
        email: row.email,
        username: row.username,
        conversationId: row.conversation_id,
        delivered: send.delivered,
        attempted: send.attempted,
        skippedReason: send.skippedReason ?? null,
        failures: send.failures?.length ?? 0,
      });
    }

    res.json({
      ok: true,
      dryRun,
      sinceHours,
      candidates: rows.length,
      withToken: rows.filter((r) => r.has_token).length,
      results,
    });
  } catch (err: any) {
    console.error('[mind/push/refire-unread-messages]', err?.message ?? err);
    res.status(500).json({ ok: false, error: err?.message ?? 'refire_failed' });
  }
}
