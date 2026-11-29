// Detects the visitor's operating system and points every download button at the matching
// package (macOS .dmg or Windows .msi), while keeping a one-click switch to the other OS.
// Pages stay static and work without JavaScript (defaulting to Mac).
(() => {
  const buttons = document.querySelectorAll('[data-release-download]');
  const osBlocks = document.querySelectorAll('[data-os]');
  const switches = document.querySelectorAll('[data-os-switch]');
  if (!buttons.length && !osBlocks.length) return;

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

  function apply(os) {
    const target = os === 'windows' ? 'windows' : 'mac';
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
    for (const block of osBlocks) {
      block.hidden = block.dataset.os !== target;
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
