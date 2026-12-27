// Poll themes. The colors and shapes are in themes.css, under [data-theme=...].
// Keep the keys in step with the theme check in the database.
const FONTS = 'https://fonts.googleapis.com/css2?display=swap&family=';

export const THEMES = {
  standard: { name: 'Standard', bar: '#cfe0f5' },
  centralism: { name: 'Democratic Centralism', bar: '#960018', fonts: 'Stalinist+One&family=Russo+One' },
  managed: { name: 'Managed Democracy', bar: '#0a1f4d', fonts: 'Black+Ops+One&family=Allerta+Stencil' },
  demokratia: { name: 'Demokratia', bar: '#ffffff', fonts: 'Caesar+Dressing&family=GFS+Neohellenic:wght@400;700' },
  consensus: { name: 'Consensus', bar: '#000000', fonts: 'Rubik+Wet+Paint&family=Permanent+Marker' },
};

export function applyTheme(key) {
  const id = THEMES[key] ? key : 'standard';
  const { bar, fonts } = THEMES[id];
  if (fonts && !document.getElementById(`fonts-${id}`)) {
    const link = document.createElement('link');
    link.id = `fonts-${id}`;
    link.rel = 'stylesheet';
    link.href = FONTS + fonts;
    document.head.append(link);
  }
  document.documentElement.dataset.theme = id;
  document.querySelector('meta[name=theme-color]').content = bar;
}
