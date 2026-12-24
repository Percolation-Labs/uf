/* Percolation Labs Documentation Interactivity — UF */
(function () {
  'use strict';

  var THEME_KEY = 'percolation-labs-theme';
  var root = document.documentElement;

  /* ------------------------------------------------------------------------
     1. Theme Persistence & Toggle (Light editorial default)
     ------------------------------------------------------------------------ */
  function getSavedTheme() {
    try {
      var stored = localStorage.getItem(THEME_KEY);
      if (stored === 'dark' || stored === 'light') return stored;
    } catch (_) {
      /* ignore storage errors */
    }
    return 'light';
  }

  function applyTheme(theme) {
    if (theme === 'dark') {
      root.setAttribute('data-theme', 'dark');
    } else {
      root.removeAttribute('data-theme');
    }
    var btn = document.getElementById('theme-toggle');
    if (btn) {
      var isDark = theme === 'dark';
      btn.setAttribute('aria-pressed', String(isDark));
      btn.setAttribute(
        'aria-label',
        isDark ? 'Switch to light theme' : 'Switch to dark theme'
      );
      btn.setAttribute(
        'title',
        isDark ? 'Switch to light theme' : 'Switch to dark theme'
      );
    }
  }

  applyTheme(getSavedTheme());

  var themeBtn = document.getElementById('theme-toggle');
  if (themeBtn) {
    themeBtn.addEventListener('click', function () {
      var next = root.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
      applyTheme(next);
      try {
        localStorage.setItem(THEME_KEY, next);
      } catch (_) {
        /* ignore storage errors */
      }
    });
  }

  /* ------------------------------------------------------------------------
     2. Mobile Sidebar Collapse
     ------------------------------------------------------------------------ */
  var menuBtn = document.getElementById('mobile-menu-btn');
  var sidebar = document.getElementById('sidebar-toc');

  function setMenuOpen(open) {
    if (!sidebar || !menuBtn) return;
    sidebar.classList.toggle('is-open', open);
    menuBtn.setAttribute('aria-expanded', String(open));
  }

  if (menuBtn && sidebar) {
    menuBtn.addEventListener('click', function () {
      setMenuOpen(!sidebar.classList.contains('is-open'));
    });

    sidebar.addEventListener('click', function (e) {
      if (e.target && e.target.closest('a')) {
        setMenuOpen(false);
      }
    });

    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape' && sidebar.classList.contains('is-open')) {
        setMenuOpen(false);
        menuBtn.focus();
      }
    });
  }

  /* ------------------------------------------------------------------------
     3. IntersectionObserver Scroll-Spy for Sticky Sidebar TOC
     ------------------------------------------------------------------------ */
  var tocLinks = Array.prototype.slice.call(
    document.querySelectorAll('.toc-link[href^="#"]')
  );

  if (tocLinks.length > 0) {
    var sections = tocLinks
      .map(function (link) {
        var id = link.getAttribute('href').slice(1);
        return document.getElementById(id);
      })
      .filter(Boolean);

    var activeId = sections[0] ? sections[0].id : null;

    function setActiveToc(id) {
      if (!id) return;
      activeId = id;
      tocLinks.forEach(function (link) {
        var match = link.getAttribute('href') === '#' + id;
        link.classList.toggle('is-active', match);
        if (match) {
          link.setAttribute('aria-current', 'location');
        } else {
          link.removeAttribute('aria-current');
        }
      });
    }

    if (activeId) setActiveToc(activeId);

    if ('IntersectionObserver' in window && sections.length > 0) {
      var visible = new Map();
      var observer = new IntersectionObserver(
        function (entries) {
          entries.forEach(function (entry) {
            visible.set(entry.target.id, entry.isIntersecting);
          });

          for (var i = 0; i < sections.length; i++) {
            if (visible.get(sections[i].id)) {
              setActiveToc(sections[i].id);
              return;
            }
          }
        },
        {
          rootMargin: '-84px 0px -58% 0px',
          threshold: [0, 0.15, 0.5]
        }
      );

      sections.forEach(function (sec) {
        observer.observe(sec);
      });
    }

    window.addEventListener(
      'scroll',
      function () {
        if (
          window.innerHeight + window.scrollY >=
          document.documentElement.scrollHeight - 24
        ) {
          var last = sections[sections.length - 1];
          if (last) setActiveToc(last.id);
        }
      },
      { passive: true }
    );
  }

  /* ------------------------------------------------------------------------
     4. Accessible Interactive Tab Panels (with Arrow Key Navigation)
     ------------------------------------------------------------------------ */
  var tabGroups = document.querySelectorAll('[data-tabs]');
  tabGroups.forEach(function (group) {
    var tabs = Array.prototype.slice.call(
      group.querySelectorAll('[role="tab"]')
    );
    var panels = Array.prototype.slice.call(
      group.querySelectorAll('[role="tabpanel"]')
    );

    function activateTab(tab, focusTab) {
      var targetId = tab.getAttribute('aria-controls');
      tabs.forEach(function (t) {
        var selected = t === tab;
        t.setAttribute('aria-selected', String(selected));
        t.setAttribute('tabindex', selected ? '0' : '-1');
      });
      panels.forEach(function (p) {
        p.hidden = p.id !== targetId;
      });
      if (focusTab) tab.focus();
    }

    tabs.forEach(function (tab, index) {
      tab.addEventListener('click', function () {
        activateTab(tab, false);
      });

      tab.addEventListener('keydown', function (e) {
        var nextIndex = null;
        if (e.key === 'ArrowRight') nextIndex = (index + 1) % tabs.length;
        else if (e.key === 'ArrowLeft')
          nextIndex = (index - 1 + tabs.length) % tabs.length;
        else if (e.key === 'Home') nextIndex = 0;
        else if (e.key === 'End') nextIndex = tabs.length - 1;

        if (nextIndex !== null) {
          e.preventDefault();
          activateTab(tabs[nextIndex], true);
        }
      });
    });
  });

  /* ------------------------------------------------------------------------
     5. Copy-to-Clipboard on All Code Blocks & Quick Install Pill
     ------------------------------------------------------------------------ */
  var copyIconSvg =
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true">' +
    '<rect x="5" y="5" width="8.5" height="8.5" rx="1.5"></rect>' +
    '<path d="M11 5V3.5A1.5 1.5 0 0 0 9.5 2h-6A1.5 1.5 0 0 0 2 3.5v6A1.5 1.5 0 0 0 3.5 11H5"></path>' +
    '</svg>';

  var checkIconSvg =
    '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" aria-hidden="true">' +
    '<path d="M3.2 8.4 6.4 11.6 12.8 4.8" stroke-linecap="round" stroke-linejoin="round"></path>' +
    '</svg>';

  function fallbackCopy(text) {
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    try {
      document.execCommand('copy');
    } finally {
      document.body.removeChild(ta);
    }
  }

  function copyText(text) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(text).catch(function () {
        fallbackCopy(text);
      });
    }
    fallbackCopy(text);
    return Promise.resolve();
  }

  function wireCopyButton(btn, getText) {
    btn.innerHTML = copyIconSvg + '<span>Copy</span>';
    btn.addEventListener('click', function () {
      var text = getText().trim();
      if (!text) return;
      copyText(text).then(function () {
        btn.classList.add('is-copied');
        btn.innerHTML = checkIconSvg + '<span>Copied</span>';
        window.clearTimeout(btn._copyTimer);
        btn._copyTimer = window.setTimeout(function () {
          btn.classList.remove('is-copied');
          btn.innerHTML = copyIconSvg + '<span>Copy</span>';
        }, 1800);
      });
    });
  }

  document.querySelectorAll('[data-copy-target]').forEach(function (btn) {
    var targetId = btn.getAttribute('data-copy-target');
    wireCopyButton(btn, function () {
      var el = document.getElementById(targetId);
      return el ? el.textContent : '';
    });
  });

  document.querySelectorAll('.code-block').forEach(function (block) {
    var pre = block.querySelector('pre');
    if (!pre) return;
    var header = block.querySelector('.code-header');
    if (!header) {
      header = document.createElement('div');
      header.className = 'code-header';
      var label = document.createElement('span');
      label.className = 'code-label';
      label.textContent = block.getAttribute('data-label') || 'snippet';
      header.appendChild(label);
      block.insertBefore(header, pre);
    }
    if (header.querySelector('.copy-btn')) return;

    var btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'copy-btn';
    btn.setAttribute('aria-label', 'Copy code to clipboard');
    header.appendChild(btn);

    wireCopyButton(btn, function () {
      return pre.textContent || '';
    });
  });

  /* ------------------------------------------------------------------------
     6. BotBoard Artifact Viewer (Schematic SVG/JSON + Board Snapshot Slot)
     ------------------------------------------------------------------------ */
  var bbCanvas = document.getElementById('bb-schematic-canvas');
  var bbInspector = document.getElementById('bb-inspector');
  var bbSourceBadge = document.getElementById('bb-schematic-source');
  var bbStatsBadge = document.getElementById('bb-schematic-stats');
  var bbLegend = document.getElementById('bb-schematic-legend');
  var bbResetBtn = document.getElementById('bb-reset-selection');
  var bbSnapshotSlot = document.getElementById('bb-snapshot-slot');

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function renderSchematicFromJson(data) {
    if (!bbCanvas || !data || !Array.isArray(data.nodes)) return;

    var nodesById = {};
    data.nodes.forEach(function (n) {
      nodesById[n.id] = n;
    });
    var edges = Array.isArray(data.edges) ? data.edges : [];

    if (bbSourceBadge) bbSourceBadge.textContent = 'docs/botboard/schematic.json';
    if (bbStatsBadge) {
      bbStatsBadge.textContent =
        data.nodes.length +
        ' modules · ' +
        edges.length +
        ' surface crossings · ' +
        (data.tracked_files || 0) +
        ' tracked files';
    }

    var svgNs = 'http://www.w3.org/2000/svg';
    var svg = document.createElementNS(svgNs, 'svg');
    svg.setAttribute('class', 'bb-svg');
    svg.setAttribute('viewBox', '0 0 808 394');
    svg.setAttribute('role', 'img');
    svg.setAttribute(
      'aria-label',
      data.title || 'BotBoard interactive surface schematic'
    );

    var defs = document.createElementNS(svgNs, 'defs');
    defs.innerHTML =
      '<marker id="bb-arrow" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">' +
      '<path d="M 0 1.5 L 9 5 L 0 8.5 z" fill="var(--muted)"></path>' +
      '</marker>' +
      '<marker id="bb-arrow-active" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">' +
      '<path d="M 0 1.5 L 9 5 L 0 8.5 z" fill="var(--accent)"></path>' +
      '</marker>';
    svg.appendChild(defs);

    var edgeLayer = document.createElementNS(svgNs, 'g');
    var nodeLayer = document.createElementNS(svgNs, 'g');
    svg.appendChild(edgeLayer);
    svg.appendChild(nodeLayer);

    function anchorPoint(from, to) {
      var fcX = from.x + from.w / 2;
      var fcY = from.y + from.h / 2;
      var tcX = to.x + to.w / 2;
      var tcY = to.y + to.h / 2;
      var dx = tcX - fcX;
      var dy = tcY - fcY;

      if (Math.abs(dx) > Math.abs(dy) * 1.15) {
        return {
          x1: dx > 0 ? from.x + from.w : from.x,
          y1: fcY,
          x2: dx > 0 ? to.x : to.x + to.w,
          y2: tcY
        };
      }
      return {
        x1: fcX,
        y1: dy > 0 ? from.y + from.h : from.y,
        x2: tcX,
        y2: dy > 0 ? to.y : to.y + to.h
      };
    }

    var edgeEls = [];
    edges.forEach(function (edge, idx) {
      var a = nodesById[edge.from];
      var b = nodesById[edge.to];
      if (!a || !b) return;

      var pts = anchorPoint(a, b);
      var midX = (pts.x1 + pts.x2) / 2;
      var midY = (pts.y1 + pts.y2) / 2;
      var bend = (idx % 2 === 0 ? -1 : 1) * (pts.y1 === pts.y2 ? 0 : 12);
      var d =
        'M ' +
        pts.x1 +
        ' ' +
        pts.y1 +
        ' Q ' +
        (midX + bend) +
        ' ' +
        (midY - Math.abs(bend) * 0.4) +
        ' ' +
        pts.x2 +
        ' ' +
        pts.y2;

      var g = document.createElementNS(svgNs, 'g');
      g.setAttribute('class', 'bb-edge');
      g.setAttribute('data-from', edge.from);
      g.setAttribute('data-to', edge.to);

      var path = document.createElementNS(svgNs, 'path');
      path.setAttribute('d', d);
      path.setAttribute('fill', 'none');
      path.setAttribute('stroke', 'var(--muted)');
      path.setAttribute('stroke-width', '1.45');
      path.setAttribute('marker-end', 'url(#bb-arrow)');
      if (edge.style === 'dashed') {
        path.setAttribute('stroke-dasharray', '5 4');
      }
      g.appendChild(path);

      var labelBg = document.createElementNS(svgNs, 'rect');
      var labelText = document.createElementNS(svgNs, 'text');
      labelText.setAttribute('x', String(midX + bend * 0.5));
      labelText.setAttribute('y', String(midY - 4));
      labelText.setAttribute('text-anchor', 'middle');
      labelText.setAttribute('fill', 'var(--muted)');
      labelText.setAttribute('font-size', '10');
      labelText.setAttribute('class', 'svg-mono');
      labelText.textContent = edge.label;

      var approxW = Math.max(44, edge.label.length * 5.9 + 10);
      labelBg.setAttribute('x', String(midX + bend * 0.5 - approxW / 2));
      labelBg.setAttribute('y', String(midY - 14));
      labelBg.setAttribute('width', String(approxW));
      labelBg.setAttribute('height', '14');
      labelBg.setAttribute('rx', '4');
      labelBg.setAttribute('fill', 'var(--bg)');
      labelBg.setAttribute('fill-opacity', '0.9');

      g.appendChild(labelBg);
      g.appendChild(labelText);
      edgeLayer.appendChild(g);
      edgeEls.push({ el: g, path: path, data: edge });
    });

    var nodeEls = [];
    data.nodes.forEach(function (node) {
      var g = document.createElementNS(svgNs, 'g');
      g.setAttribute('class', 'bb-node');
      g.setAttribute('data-node-id', node.id);
      g.setAttribute('tabindex', '0');
      g.setAttribute('role', 'button');
      g.setAttribute(
        'aria-label',
        'Inspect module ' + node.label + ' (' + node.subtitle + ')'
      );

      var fill = 'var(--surface)';
      var stroke = 'var(--border)';
      var tagColor = 'var(--muted)';
      if (node.kind === 'surface') {
        fill = 'var(--accent-soft)';
        stroke = 'var(--accent)';
        tagColor = 'var(--accent-ink)';
      } else if (node.kind === 'external') {
        fill = node.id === 'ufd' ? 'var(--ufd-soft)' : 'var(--ufs-soft)';
        stroke = node.id === 'ufd' ? 'var(--ufd-accent)' : 'var(--ufs-accent)';
        tagColor = stroke;
      }

      var rect = document.createElementNS(svgNs, 'rect');
      rect.setAttribute('class', 'bb-node-box');
      rect.setAttribute('x', String(node.x));
      rect.setAttribute('y', String(node.y));
      rect.setAttribute('width', String(node.w));
      rect.setAttribute('height', String(node.h));
      rect.setAttribute('rx', '10');
      rect.setAttribute('fill', fill);
      rect.setAttribute('stroke', stroke);
      rect.setAttribute('stroke-width', '1.5');
      if (node.kind === 'external') {
        rect.setAttribute('stroke-dasharray', '5 3');
      }
      g.appendChild(rect);

      var title = document.createElementNS(svgNs, 'text');
      title.setAttribute('x', String(node.x + 14));
      title.setAttribute('y', String(node.y + 24));
      title.setAttribute('fill', 'var(--ink)');
      title.setAttribute('font-size', '13.5');
      title.setAttribute('font-weight', '700');
      title.setAttribute('class', 'svg-mono');
      title.textContent = node.label;
      g.appendChild(title);

      var sub = document.createElementNS(svgNs, 'text');
      sub.setAttribute('x', String(node.x + 14));
      sub.setAttribute('y', String(node.y + 42));
      sub.setAttribute('fill', 'var(--muted)');
      sub.setAttribute('font-size', '11.5');
      sub.textContent = node.subtitle;
      g.appendChild(sub);

      var meta = document.createElementNS(svgNs, 'text');
      meta.setAttribute('x', String(node.x + 14));
      meta.setAttribute('y', String(node.y + 62));
      meta.setAttribute('fill', tagColor);
      meta.setAttribute('font-size', '10.5');
      meta.setAttribute('font-weight', '600');
      meta.setAttribute('class', 'svg-mono');
      meta.textContent =
        node.fileCount > 0
          ? node.fileCount + ' files · ' + node.kind
          : 'external · ' + (node.id === 'ufs' ? 'storage' : 'consumer');
      g.appendChild(meta);

      nodeLayer.appendChild(g);
      nodeEls.push({ el: g, data: node });
    });

    var defaultInspectorHtml = bbInspector ? bbInspector.innerHTML : '';
    var selectedId = null;

    function selectNode(id) {
      selectedId = id;
      if (!id) {
        nodeEls.forEach(function (n) {
          n.el.classList.remove('is-selected', 'is-dimmed');
        });
        edgeEls.forEach(function (e) {
          e.el.classList.remove('is-highlighted', 'is-dimmed');
          e.path.setAttribute('marker-end', 'url(#bb-arrow)');
        });
        if (bbResetBtn) bbResetBtn.hidden = true;
        if (bbInspector) bbInspector.innerHTML = defaultInspectorHtml;
        return;
      }

      var connected = {};
      connected[id] = true;
      var inbound = [];
      var outbound = [];

      edgeEls.forEach(function (e) {
        var match = e.data.from === id || e.data.to === id;
        e.el.classList.toggle('is-highlighted', match);
        e.el.classList.toggle('is-dimmed', !match);
        e.path.setAttribute(
          'marker-end',
          match ? 'url(#bb-arrow-active)' : 'url(#bb-arrow)'
        );
        if (match) {
          connected[e.data.from] = true;
          connected[e.data.to] = true;
          if (e.data.from === id) outbound.push(e.data);
          else inbound.push(e.data);
        }
      });

      nodeEls.forEach(function (n) {
        var isSel = n.data.id === id;
        n.el.classList.toggle('is-selected', isSel);
        n.el.classList.toggle('is-dimmed', !connected[n.data.id]);
      });

      if (bbResetBtn) bbResetBtn.hidden = false;

      var node = nodesById[id];
      if (bbInspector && node) {
        var filesHtml = (node.keyFiles || [])
          .map(function (f) {
            if (f.indexOf('https://') === 0) {
              return (
                '<li><a href="' +
                escapeHtml(f) +
                '" target="_blank" rel="noopener noreferrer">' +
                escapeHtml(f) +
                '</a></li>'
              );
            }
            return '<li><code>' + escapeHtml(f) + '</code></li>';
          })
          .join('');

        var crossingsHtml = []
          .concat(
            outbound.map(function (e) {
              return (
                '<li>&rarr; <strong>' +
                escapeHtml(e.to) +
                '</strong>: <code>' +
                escapeHtml(e.label) +
                '</code></li>'
              );
            }),
            inbound.map(function (e) {
              return (
                '<li>&larr; <strong>' +
                escapeHtml(e.from) +
                '</strong>: <code>' +
                escapeHtml(e.label) +
                '</code></li>'
              );
            })
          )
          .join('');

        var countLabel =
          node.fileCount > 0
            ? node.fileCount + ' source files'
            : 'External ecosystem boundary';

        bbInspector.innerHTML =
          '<div class="bb-inspector-head">' +
          '<h3 class="bb-inspector-title"><code>' +
          escapeHtml(node.label) +
          '</code> <span>' +
          escapeHtml(node.subtitle) +
          '</span></h3>' +
          '<span class="bb-pill is-accent">' +
          escapeHtml(countLabel) +
          '</span>' +
          '</div>' +
          '<p class="bb-inspector-desc">' +
          escapeHtml(node.responsibilities) +
          '<br><strong>Contract:</strong> <code>' +
          escapeHtml(node.contract) +
          '</code></p>' +
          '<div class="bb-inspector-grid">' +
          '<div class="bb-inspector-box">' +
          '<p class="bb-inspector-label">Directed Surface Crossings</p>' +
          '<ul class="bb-inspector-list">' +
          (crossingsHtml || '<li>None</li>') +
          '</ul>' +
          '</div>' +
          '<div class="bb-inspector-box">' +
          '<p class="bb-inspector-label">Key Files / Reference</p>' +
          '<ul class="bb-inspector-list">' +
          (filesHtml || '<li>None</li>') +
          '</ul>' +
          '</div>' +
          '</div>';
      }
    }

    nodeEls.forEach(function (n) {
      n.el.addEventListener('click', function (ev) {
        ev.stopPropagation();
        selectNode(selectedId === n.data.id ? null : n.data.id);
      });
      n.el.addEventListener('keydown', function (ev) {
        if (ev.key === 'Enter' || ev.key === ' ') {
          ev.preventDefault();
          selectNode(selectedId === n.data.id ? null : n.data.id);
        }
      });
    });

    svg.addEventListener('click', function () {
      if (selectedId) selectNode(null);
    });

    if (bbResetBtn) {
      bbResetBtn.addEventListener('click', function () {
        selectNode(null);
      });
    }

    bbCanvas.innerHTML = '';
    bbCanvas.appendChild(svg);
  }

  function initBotBoardSchematic() {
    if (!bbCanvas) return;

    fetch('botboard/schematic.svg', { cache: 'no-cache' })
      .then(function (res) {
        if (!res.ok) throw new Error('no custom svg');
        var ct = (res.headers.get('content-type') || '').toLowerCase();
        return res.text().then(function (text) {
          if (ct.indexOf('svg') === -1 && text.indexOf('<svg') === -1) {
            throw new Error('not svg');
          }
          return text;
        });
      })
      .then(function (svgMarkup) {
        bbCanvas.innerHTML = svgMarkup;
        var injected = bbCanvas.querySelector('svg');
        if (injected) {
          injected.style.width = '100%';
          injected.style.height = 'auto';
          injected.style.display = 'block';
        }
        if (bbSourceBadge) bbSourceBadge.textContent = 'docs/botboard/schematic.svg';
        if (bbStatsBadge) bbStatsBadge.textContent = 'Custom BotBoard SVG';
        if (bbLegend) bbLegend.hidden = true;
      })
      .catch(function () {
        fetch('botboard/schematic.json', { cache: 'no-cache' })
          .then(function (res) {
            if (!res.ok) throw new Error('failed to load schematic.json');
            return res.json();
          })
          .then(renderSchematicFromJson)
          .catch(function () {
            bbCanvas.innerHTML =
              '<p class="tab-panel-desc" style="margin:0;">Serve <code>docs/</code> over HTTP (or view on GitHub Pages) to load <code>docs/botboard/schematic.json</code> interactively.</p>';
          });
      });
  }

  function initBotBoardSnapshotSlot() {
    if (!bbSnapshotSlot) return;

    fetch('botboard/board.html', { method: 'HEAD', cache: 'no-cache' })
      .then(function (res) {
        if (!res.ok) throw new Error('no board.html');
        var ct = (res.headers.get('content-type') || '').toLowerCase();
        if (ct && ct.indexOf('text/html') === -1) {
          throw new Error('not html');
        }
        bbSnapshotSlot.innerHTML =
          '<div class="bb-toolbar">' +
          '<div class="bb-toolbar-meta">' +
          '<span class="bb-pill is-accent">docs/botboard/board.html</span>' +
          '<span class="bb-pill">Sandboxed snapshot</span>' +
          '</div>' +
          '<a class="bb-reset-btn" href="botboard/board.html" target="_blank" rel="noopener noreferrer">Open full screen &rarr;</a>' +
          '</div>' +
          '<div class="bb-snapshot-frame-wrap">' +
          '<iframe class="bb-snapshot-frame" src="botboard/board.html" title="BotBoard public board snapshot" sandbox="allow-scripts allow-same-origin" loading="lazy"></iframe>' +
          '</div>';
      })
      .catch(function () {
        /* Keep the default ready-to-drop snapshot card rendered in HTML */
      });
  }

  initBotBoardSchematic();
  initBotBoardSnapshotSlot();
})();
