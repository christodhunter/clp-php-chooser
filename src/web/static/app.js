(function () {
  'use strict';
  var BASE = '/phpctl/api/';
  var SOURCES = ['cloudpanel', 'sury', 'distro'];
  var state = { csrf: null, busy: false, job: null, pending: null, versions: [] };
  var $ = function (id) { return document.getElementById(id); };

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text !== undefined && text !== null) e.textContent = String(text);
    return e;
  }

  function showAlert(kind, text) {
    var a = $('alert');
    if (!text) { a.hidden = true; a.textContent = ''; return; }
    a.className = 'alert ' + kind;
    a.textContent = text;
    a.hidden = false;
  }

  function api(method, path, body) {
    var opts = { method: method, credentials: 'same-origin', headers: { 'Accept': 'application/json' } };
    if (method === 'POST') {
      opts.headers['Content-Type'] = 'application/json';
      opts.headers['X-CSRF-Token'] = state.csrf || '';
      opts.body = JSON.stringify(body || {});
    }
    return fetch(BASE + path, opts).then(function (r) {
      var ct = r.headers.get('Content-Type') || '';
      if (ct.indexOf('application/json') !== 0) {
        throw new Error('Your CloudPanel session has probably expired. Reload the page and log in again.');
      }
      return r.json().then(function (j) {
        if (!j.ok) { var e = new Error(j.message || j.error || 'request failed'); e.code = j.error; throw e; }
        return j.data;
      });
    });
  }

  function loadCsrf() { return api('GET', 'csrf').then(function (d) { state.csrf = d.token; }); }

  function setBusy(b) {
    state.busy = b;
    var btns = document.querySelectorAll('button[data-lock], select[data-lock], #btn-doctor, #btn-refresh');
    for (var i = 0; i < btns.length; i++) btns[i].disabled = b || btns[i].getAttribute('data-off') === '1';
  }

  // a distro target this release does not ship is not offered at all (status --json "unavailable"); other sources
  // that cannot be used stay listed, disabled, with the reason
  function hiddenSource(v, s) { return s === 'distro' && !!(v.unavailable || {})[s]; }

  function sourceBadge(src) { return el('span', 'badge ' + (SOURCES.indexOf(src) >= 0 ? src : 'mixed'), src || 'unknown'); }

  function renderRows(versions) {
    state.versions = versions;
    var tb = $('rows');
    tb.textContent = '';
    versions.filter(function (v) { return v.installed; }).forEach(function (v) {
      var tr = document.createElement('tr');
      function cell(label) { var td = document.createElement('td'); td.setAttribute('data-label', label); tr.appendChild(td); return td; }
      var c = cell('Version');
      c.appendChild(el('strong', null, 'PHP ' + v.version));
      if (v.panel_critical) { c.appendChild(document.createTextNode(' ')); c.appendChild(el('span', 'badge critical', 'panel-critical')); }
      cell('Source').appendChild(sourceBadge(v.source));
      cell('Build').appendChild(el('span', 'mono', v.build || ''));
      cell('FPM').appendChild(el('span', 'badge ' + (v.fpm === 'active' ? 'ok' : 'warn'), v.fpm || 'unknown'));
      var sites = (v.pools || []).map(function (p) { return p.domain; });
      cell('Sites').textContent = sites.length ? sites.join(', ') : 'none';
      var upd = cell('Updates');
      if (v.held_back) upd.appendChild(el('span', 'badge warn', 'held back (' + (v.upgrades_pending || 0) + ')'));
      else upd.textContent = v.upgrades_pending ? String(v.upgrades_pending) + ' pending' : 'up to date';
      cell('Extensions').textContent = String(v.extensions);

      var act = cell('Actions');
      var wrap = el('div', 'row-actions');
      if (v.panel_critical) {
        wrap.appendChild(el('span', 'muted', 'Switching disabled. ' + (v.critical_reason || 'Used by CloudPanel')));
      } else {
        var sel = document.createElement('select');
        sel.setAttribute('aria-label', 'Switch PHP ' + v.version + ' to source');
        sel.setAttribute('data-lock', '1');
        var o0 = el('option', null, 'Switch to...'); o0.value = ''; sel.appendChild(o0);
        var unav = v.unavailable || {}, usable = 0;
        SOURCES.forEach(function (s) {
          if (s === v.source || hiddenSource(v, s)) return;
          var o = el('option', null, unav[s] ? s + ' (not available)' : s); o.value = s;
          if (unav[s]) { o.disabled = true; o.title = unav[s]; } else usable++;
          sel.appendChild(o);
        });
        var go = el('button', 'btn btn-blue', 'Plan');
        go.type = 'button'; go.setAttribute('data-lock', '1');
        go.setAttribute('aria-label', 'Plan switch of PHP ' + v.version);
        go.addEventListener('click', function () {
          if (!sel.value) { sel.focus(); showAlert('info', 'Pick a target source for PHP ' + v.version + ' first.'); return; }
          planSwitch(v.version, sel.value, go);
        });
        var rb = el('button', 'btn btn-danger', 'Rollback');
        rb.type = 'button'; rb.setAttribute('data-lock', '1');
        rb.setAttribute('aria-label', 'Roll back PHP ' + v.version);
        if (!v.managed_source && !v.pin) { rb.setAttribute('data-off', '1'); rb.title = 'Nothing to roll back'; }
        rb.addEventListener('click', function () { confirmRollback(v.version, rb); });
        if (usable) { wrap.appendChild(sel); wrap.appendChild(go); }
        else wrap.appendChild(el('span', 'muted', 'No other source available'));
        wrap.appendChild(rb);
      }
      act.appendChild(wrap);
      if (!v.panel_critical) {
        Object.keys(v.unavailable || {}).forEach(function (s) {
          if (s !== v.source && !hiddenSource(v, s)) act.appendChild(el('div', 'muted', s + ': ' + v.unavailable[s]));
        });
      }
      tb.appendChild(tr);
    });
    $('distro-note').hidden = !versions.some(function (v) {
      return v.installed && !v.panel_critical && v.source !== 'distro' && hiddenSource(v, 'distro');
    });
    setBusy(state.busy);
  }

  function refresh() {
    return api('GET', 'status').then(function (d) { renderRows(d.versions || []); })
      .catch(function (e) { showAlert('error', e.message); });
  }

  // ---- dialog
  var lastFocus = null;
  function openDialog(title, sub, planText, okLabel, onOk, opener) {
    lastFocus = opener || document.activeElement;
    $('dlg-title').textContent = title;
    $('dlg-sub').textContent = sub;
    $('dlg-plan').textContent = planText;
    $('dlg-ok').textContent = okLabel;
    state.pending = onOk;
    var d = $('dlg');
    if (typeof d.showModal === 'function') d.showModal(); else d.setAttribute('open', '');
    $('dlg-cancel').focus();
  }
  function closeDialog() {
    var d = $('dlg');
    if (typeof d.close === 'function') d.close(); else d.removeAttribute('open');
    state.pending = null;
    if (lastFocus && lastFocus.focus) lastFocus.focus();
  }

  function planText(p) {
    var lines = [];
    lines.push((p.message || '').toString());
    lines.push('');
    if (p.from !== undefined) lines.push('PHP ' + p.version + ': ' + p.from + ' -> ' + p.target);
    if (p.install && p.install.length) lines.push('Packages to install/replace (' + p.install.length + '):\n  ' + p.install.join('\n  '));
    lines.push('Packages to remove: ' + (p.remove && p.remove.length ? '\n  ' + p.remove.join('\n  ') : 'none'));
    if (p.steps && p.steps.length) lines.push('\nSteps:\n  ' + p.steps.join('\n  '));
    if (p.warnings && p.warnings.length) lines.push('\nWarnings:\n  ' + p.warnings.join('\n  '));
    return lines.join('\n');
  }

  // L10: php<ver>-fpm is restarted (apt's own postinst restarts it too), so requests in flight on that version are dropped
  function restartNotice(version) {
    var n = 0;
    state.versions.forEach(function (v) { if (v.version === version) n = (v.pools || []).length; });
    return ' php' + version + '-fpm is restarted during the switch (and again on a rollback): ' +
      (n ? n + ' site' + (n === 1 ? '' : 's') + ' using PHP ' + version : 'sites using PHP ' + version) +
      ' may drop requests that are in flight for a few seconds.';
  }

  function planSwitch(version, source, opener) {
    showAlert(null);
    setBusy(true);
    showAlert('info', 'Planning PHP ' + version + ' -> ' + source + ' (dry run, can take a minute)...');
    api('POST', 'plan', { version: version, source: source }).then(function (p) {
      showAlert(null);
      setBusy(false);
      if (!p.ok) { showAlert('error', 'Plan refused: ' + (p.message || 'unknown reason')); return; }
      if (p.changed === false && /nothing to do/.test(p.message || '') ) { showAlert('info', p.message); return; }
      openDialog('Switch PHP ' + version + ' to ' + source + '?',
        'This is the dry-run plan. Nothing has changed yet. The site pools keep their settings, and an automatic rollback runs if verification fails.' + restartNotice(version),
        planText(p), 'Switch to ' + source, function () { startJob('switch', { version: version, source: source }); }, opener);
    }).catch(function (e) { setBusy(false); showAlert('error', e.message); });
  }

  function confirmRollback(version, opener) {
    openDialog('Roll back PHP ' + version + '?',
      'Restores the packages and the source saved before the last switch of PHP ' + version + '.' + restartNotice(version),
      'Restores the exact packages saved by the last switch.', 'Roll back',
      function () { startJob('rollback', { version: version }); }, opener);
  }

  // ---- jobs
  function startJob(kind, body) {
    showAlert(null);
    setBusy(true);
    api('POST', kind, body).then(function (d) { watchJob(d.job, kind + ' PHP ' + body.version + (body.source ? ' -> ' + body.source : '')); })
      .catch(function (e) { setBusy(false); showAlert('error', e.message); });
  }

  function watchJob(id, title) {
    state.job = id;
    setBusy(true);
    $('job-card').hidden = false;
    $('job-title').textContent = title || 'Job ' + id;
    var st = $('job-status'); st.className = 'badge run'; st.textContent = 'running';
    $('job-card').scrollIntoView({ block: 'nearest' });
    (function poll() {
      api('GET', 'job/' + encodeURIComponent(id)).then(function (j) {
        var log = $('job-log');
        var atBottom = log.scrollHeight - log.scrollTop - log.clientHeight < 40;
        log.textContent = j.log || '';
        if (atBottom) log.scrollTop = log.scrollHeight;
        if (j.status === 'running') { setTimeout(poll, 1500); return; }
        st.className = 'badge ' + (j.status === 'ok' ? 'ok' : 'fail');
        st.textContent = j.status === 'ok' ? 'succeeded' : 'failed (exit ' + j.exit_code + ')';
        showAlert(j.status === 'ok' ? 'ok' : 'error', (j.status === 'ok' ? 'Finished: ' : 'Failed: ') + (title || id) + (j.note ? ' (' + j.note + ')' : ''));
        state.job = null; setBusy(false); refresh();
      }).catch(function (e) { showAlert('error', e.message); state.job = null; setBusy(false); });
    })();
  }

  function resumeJob() {
    return api('GET', 'jobs').then(function (d) {
      var run = (d.jobs || []).filter(function (j) { return j.status === 'running'; })[0];
      if (run) watchJob(run.id, run.action + ' PHP ' + run.version + (run.source ? ' -> ' + run.source : ''));
    }).catch(function () {});
  }

  // ---- doctor
  // the page is not locked while doctor runs: the modal already blocks it, and the opener must stay focusable
  var doctorRunning = false, doctorOpener = null;

  function doctorStatus(cls, text) {
    var p = $('doctor-status');
    p.className = cls;
    p.textContent = text;
  }

  function openDoctor() {
    var d = $('doctor-dlg');
    doctorOpener = $('btn-doctor');
    // clear the previous run first, so it is never shown as the current one
    $('doctor-list').textContent = '';
    $('doctor-result').textContent = '';
    $('doctor-result').className = 'badge';
    doctorStatus('', 'Doctor is running...');
    if (typeof d.showModal === 'function') d.showModal(); else d.setAttribute('open', '');
    $('doctor-close').focus();
    runDoctor();
  }

  function closeDoctor() {
    var d = $('doctor-dlg');
    if (typeof d.close === 'function') d.close(); else { d.removeAttribute('open'); doctorClosed(); }
  }

  function doctorClosed() { if (doctorOpener && doctorOpener.focus) doctorOpener.focus(); }

  function runDoctor() {
    if (doctorRunning) return;   // closed and reopened before the answer: wait for the same run
    doctorRunning = true;
    api('GET', 'doctor').then(function (d) {
      doctorRunning = false;
      var r = $('doctor-result'); r.textContent = d.result || '';
      r.className = 'badge ' + (d.result === 'PASS' ? 'ok' : d.result === 'WARN' ? 'warn' : 'fail');
      var ul = $('doctor-list'); ul.textContent = '';
      (d.checks || []).forEach(function (c) {
        var li = el('li');
        li.appendChild(el('span', 'badge ' + (c.level === 'PASS' ? 'ok' : c.level === 'WARN' ? 'warn' : 'fail'), c.level));
        li.appendChild(el('span', null, c.message));
        ul.appendChild(li);
      });
      doctorStatus('visually-hidden', 'Doctor finished: ' + (d.result || 'no result'));   // announced, not shown
    }).catch(function (e) { doctorRunning = false; doctorStatus('error', e.message); });
  }

  document.addEventListener('DOMContentLoaded', function () {
    $('btn-refresh').addEventListener('click', refresh);
    $('btn-doctor').addEventListener('click', openDoctor);
    $('doctor-close').addEventListener('click', closeDoctor);
    $('doctor-dlg').addEventListener('close', doctorClosed);   // also fires on Escape
    $('dlg-cancel').addEventListener('click', closeDialog);
    $('dlg-ok').addEventListener('click', function () { var f = state.pending; closeDialog(); if (f) f(); });
    $('dlg').addEventListener('cancel', function () { state.pending = null; });
    loadCsrf().then(function () { return refresh(); }).then(resumeJob)
      .catch(function (e) { showAlert('error', e.message); });
  });
})();
