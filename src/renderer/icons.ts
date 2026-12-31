/**
 * Crisp uniform-stroke SVG icon set + sculpted Muse Switcher brand logo.
 */

export const BRAND_LOGO_SVG = `
<svg viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg" aria-hidden="true">
  <defs>
    <linearGradient id="ms-back-card" x1="16" y1="6" x2="58" y2="52" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#0d6efd"/>
      <stop offset="100%" stop-color="#3b82f6"/>
    </linearGradient>
    <linearGradient id="ms-front-card" x1="28" y1="14" x2="28" y2="58" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#fffefc"/>
      <stop offset="100%" stop-color="#f7f4ef"/>
    </linearGradient>
    <linearGradient id="ms-m-blue" x1="14" y1="26" x2="44" y2="48" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#0055e8"/>
      <stop offset="100%" stop-color="#1680ff"/>
    </linearGradient>
    <filter id="ms-shadow" x="-15%" y="-15%" width="130%" height="135%">
      <feDropShadow dx="0" dy="2" stdDeviation="2.4" flood-color="#0f2557" flood-opacity="0.18"/>
    </filter>
  </defs>
  <g transform="translate(36 27) rotate(6)">
    <rect x="-20" y="-20" width="40" height="40" rx="10" fill="url(#ms-back-card)"/>
  </g>
  <g transform="translate(32.5 30.5) rotate(2.5)" filter="url(#ms-shadow)">
    <rect x="-21" y="-21" width="42" height="42" rx="10.5" fill="#eaf2ff" stroke="#bfd9fe" stroke-width="1"/>
  </g>
  <g transform="translate(29 35)" filter="url(#ms-shadow)">
    <rect x="-22" y="-22" width="44" height="44" rx="11" fill="url(#ms-front-card)" stroke="#ffffff" stroke-width="1.2"/>
    <path d="M-10.5 0.5 C-8.5 -3.5, -6 -8.5, -4.5 -8.5 C-3 -8.5, -6.5 5.5, -5.5 7.5 C-4 4.5, 1.5 -6.5, 3.5 -6.5 C5 -6.5, 2 6, 3 7.5 C4.5 4.5, 9 -4, 10.5 -4 C12 -4, 9 5.5, 10 7 C11 8, 14 4.5, 16 1.5"
          stroke="#60a5fa" stroke-opacity="0.28" stroke-width="4" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M-12.5 2 C-10.5 -2, -8 -7, -6.5 -7 C-5 -7, -8.5 7, -7.5 9 C-6 6, -0.5 -5, 1.5 -5 C3 -5, 0 7.5, 1 9 C2.5 6, 7 -2.5, 8.5 -2.5 C10 -2.5, 7 7, 8 8.5 C9 9.5, 12 6, 14 3"
          stroke="url(#ms-m-blue)" stroke-width="4.2" stroke-linecap="round" stroke-linejoin="round"/>
  </g>
</svg>`;

const svg = (paths: string, size = 16) =>
  `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${paths}</svg>`;

export const ICO = {
  globe: svg(
    `<circle cx="12" cy="12" r="10"/><line x1="2" y1="12" x2="22" y2="12"/><path d="M12 2a15.3 15.3 0 0 1 4 10 15.3 15.3 0 0 1-4 10 15.3 15.3 0 0 1-4-10 15.3 15.3 0 0 1 4-10z"/>`,
    14
  ),
  sun: svg(
    `<circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/>`,
    16
  ),
  moon: svg(`<path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z"/>`, 16),
  plus: svg(`<path d="M12 5v14"/><path d="M5 12h14"/>`, 14),
  refresh: svg(`<path d="M21 12a9 9 0 1 1-2.64-6.36"/><path d="M21 3v6h-6"/>`, 14),
  sliders: svg(
    `<line x1="4" y1="21" x2="4" y2="14"/><line x1="4" y1="10" x2="4" y2="3"/><line x1="12" y1="21" x2="12" y2="12"/><line x1="12" y1="8" x2="12" y2="3"/><line x1="20" y1="21" x2="20" y2="16"/><line x1="20" y1="12" x2="20" y2="3"/><line x1="1" y1="14" x2="7" y2="14"/><line x1="9" y1="8" x2="15" y2="8"/><line x1="17" y1="16" x2="23" y2="16"/>`,
    13
  ),
  cookie: svg(
    `<path d="M12 2a10 10 0 1 0 10 10 4 4 0 0 1-5-5 4 4 0 0 1-5-5"/><path d="M8.5 8.5v.01"/><path d="M16 15.5v.01"/><path d="M12 12v.01"/><path d="M11 17v.01"/><path d="M7 14v.01"/>`,
    13
  ),
  mail: svg(
    `<rect width="20" height="16" x="2" y="4" rx="2"/><path d="m22 7-8.97 5.7a1.94 1.94 0 0 1-2.06 0L2 7"/>`,
    13
  ),
  logout: svg(
    `<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/>`,
    13
  ),
  trash: svg(
    `<path d="M3 6h18"/><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"/><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"/>`,
    13
  ),
  sparkles: svg(
    `<path d="m12 3-1.912 5.813a2 2 0 0 1-1.275 1.275L3 12l5.813 1.912a2 2 0 0 1 1.275 1.275L12 21l1.912-5.813a2 2 0 0 1 1.275-1.275L21 12l-5.813-1.912a2 2 0 0 1-1.275-1.275L12 3Z"/>`,
    14
  ),
  download: svg(
    `<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>`,
    14
  ),
  upload: svg(
    `<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>`,
    14
  ),
  pin: svg(
    `<line x1="12" y1="17" x2="12" y2="22"/><path d="M5 17h14v-1.76a2 2 0 0 0-1.11-1.79l-1.78-.9A2 2 0 0 1 15 10.76V6h1a2 2 0 0 0 0-4H8a2 2 0 0 0 0 4h1v4.76a2 2 0 0 1-1.11 1.79l-1.78.9A2 2 0 0 0 5 15.24Z"/>`,
    13
  ),
  zap: svg(`<polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/>`, 14),
  lock: svg(
    `<rect width="18" height="11" x="3" y="11" rx="2" ry="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/>`,
    14
  ),
  close: svg(`<path d="M18 6 6 18"/><path d="m6 6 12 12"/>`, 14),
  sidebar: svg(
    `<rect width="18" height="18" x="3" y="3" rx="3"/><line x1="9" y1="3" x2="9" y2="21"/>`,
    15
  ),
  search: svg(
    `<circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.65" y2="16.65"/>`,
    13
  ),
  arrowLeft: svg(
    `<line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/>`,
    14
  ),
  arrowRight: svg(
    `<line x1="5" y1="12" x2="19" y2="12"/><polyline points="12 5 19 12 12 19"/>`,
    14
  ),
  home: svg(
    `<path d="m3 9 9-7 9 7v11a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><polyline points="9 22 9 12 15 12 15 22"/>`,
    14
  ),
  link: svg(
    `<path d="M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71"/><path d="M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71"/>`,
    14
  ),
  shield: svg(
    `<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>`,
    14
  ),
  columns: svg(
    `<rect x="3" y="4" width="18" height="16" rx="2.5"/><line x1="12" y1="4" x2="12" y2="20"/>`,
    15
  ),
  swap: svg(
    `<path d="M8 7h12m0 0-3-3m3 3-3 3"/><path d="M16 17H4m0 0 3 3m-3-3 3-3"/>`,
    13
  ),
  key: svg(
    `<circle cx="7.5" cy="15.5" r="5.5"/><path d="m21 2-9.6 9.6"/><path d="m15.5 7.5 3 3L22 7l-3-3"/>`,
    14
  ),
  eye: svg(
    `<path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/>`,
    14
  ),
  eyeOff: svg(
    `<path d="M9.88 9.88a3 3 0 1 0 4.24 4.24"/><path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"/><path d="M6.61 6.61A13.526 13.526 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61"/><line x1="2" y1="2" x2="22" y2="22"/>`,
    14
  ),
  more: svg(
    `<circle cx="5" cy="12" r="1.5" fill="currentColor" stroke="none"/><circle cx="12" cy="12" r="1.5" fill="currentColor" stroke="none"/><circle cx="19" cy="12" r="1.5" fill="currentColor" stroke="none"/>`,
    14
  ),
  chevronRight: svg(
    `<polyline points="9 18 15 12 9 6"/>`,
    13
  ),
};
