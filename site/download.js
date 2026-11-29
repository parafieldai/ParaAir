// Detects the visitor's operating system and adapts download buttons, platform copy,
// and laptop/panel visuals between macOS and Windows, while keeping a one-click OS switch.
// Pages stay static and work without JavaScript (defaulting to Mac).
(() => {
  const buttons = document.querySelectorAll('[data-release-download]');
  const osBlocks = document.querySelectorAll('[data-os]');
  const osImages = document.querySelectorAll('[data-os-src]');
  const osSvgImages = document.querySelectorAll('[data-os-href]');
  const osArias = document.querySelectorAll('[data-os-aria]');
  const switches = document.querySelectorAll('[data-os-switch]');
  if (!buttons.length && !osBlocks.length && !osImages.length && !osSvgImages.length) return;

  function queryOverride() {
    try {
      const search = window.location && window.location.search ? window.location.search : '';
      const params = new URLSearchParams(search);
      const raw = (params.get('os') || '').toLowerCase();
      if (raw === 'windows' || raw === 'win') return 'windows';
      if (raw === 'mac' || raw === 'macos') return 'mac';
    } catch (_) {}
    return null;
  }

  function detectOS() {
    const override = queryOverride();
    if (override) return override;
    const nav = window.navigator || {};
    const uad = nav.userAgentData && typeof nav.userAgentData.platform === 'string'
      ? nav.userAgentData.platform : '';
    const platform = uad || nav.platform || '';
    const ua = nav.userAgent || '';
    if (/win/i.test(platform) || /windows/i.test(ua)) return 'windows';
    return 'mac';
  }

  for (const button of buttons) {
    if (!button.dataset.macDownload) {
      button.dataset.macDownload = button.getAttribute('href') || '';
    }
  }
  for (const img of osImages) {
    if (!img.dataset.macSrc) img.dataset.macSrc = img.getAttribute('src') || '';
    if (!img.dataset.macAlt) img.dataset.macAlt = img.getAttribute('alt') || '';
  }
  for (const svgImg of osSvgImages) {
    if (!svgImg.dataset.macHref) svgImg.dataset.macHref = svgImg.getAttribute('href') || '';
  }
  for (const el of osArias) {
    if (!el.dataset.macAria) el.dataset.macAria = el.getAttribute('aria-label') || '';
  }

  function apply(os) {
    const target = os === 'windows' ? 'windows' : 'mac';
    const root = document.documentElement;
    if (root && root.dataset) {
      root.dataset.os = target;
      const nextTitle = target === 'windows' ? root.dataset.winTitle : root.dataset.macTitle;
      if (nextTitle) document.title = nextTitle;
    }

    for (const button of buttons) {
      const href = target === 'windows'
        ? (button.dataset.winDownload || button.dataset.macDownload)
        : button.dataset.macDownload;
      if (href) button.setAttribute('href', href);
      const label = button.querySelector ? button.querySelector('[data-release-button-label]') : null;
      const text = target === 'windows'
        ? (button.dataset.winLabelText || 'Download for Windows')
        : (button.dataset.macLabelText || 'Download for Mac');
      if (label) {
        label.textContent = text;
      } else {
        button.textContent = text;
      }
    }

    const liveOsBlocks = typeof document.querySelectorAll === 'function' ? document.querySelectorAll('[data-os]') : osBlocks;
    for (const block of (liveOsBlocks.length ? liveOsBlocks : osBlocks)) {
      const hide = block.dataset.os !== target;
      block.hidden = hide;
      if (typeof block.toggleAttribute === 'function') {
        block.toggleAttribute('hidden', hide);
      } else if (hide && typeof block.setAttribute === 'function') {
        block.setAttribute('hidden', '');
      } else if (!hide && typeof block.removeAttribute === 'function') {
        block.removeAttribute('hidden');
      }
    }

    for (const img of osImages) {
      const src = target === 'windows' ? (img.dataset.winSrc || img.dataset.macSrc) : img.dataset.macSrc;
      const alt = target === 'windows' ? (img.dataset.winAlt || img.dataset.macAlt) : img.dataset.macAlt;
      if (src) img.setAttribute('src', src);
      if (alt !== undefined) img.setAttribute('alt', alt);
    }

    for (const svgImg of osSvgImages) {
      const href = target === 'windows' ? (svgImg.dataset.winHref || svgImg.dataset.macHref) : svgImg.dataset.macHref;
      if (href) svgImg.setAttribute('href', href);
    }

    for (const el of osArias) {
      const label = target === 'windows' ? (el.dataset.winAria || el.dataset.macAria) : el.dataset.macAria;
      if (label) el.setAttribute('aria-label', label);
    }

    if (typeof window.dispatchEvent === 'function' && typeof CustomEvent === 'function') {
      window.dispatchEvent(new CustomEvent('paraair-os-change', { detail: { os: target } }));
    }
  }

  for (const toggle of switches) {
    if (typeof toggle.addEventListener === 'function') {
      toggle.addEventListener('click', () => {
        const next = toggle.dataset.osSwitch;
        if (next === 'windows' || next === 'mac') apply(next);
      });
    }
  }

  apply(detectOS());
})();
