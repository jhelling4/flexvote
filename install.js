// Installing Flex Vote as an app. Android browsers offer a prompt we can show;
// iPhones and iPads only allow it from the Share menu, so they get instructions.
let offer = null;
let redraw = () => {};

window.addEventListener('beforeinstallprompt', (e) => { e.preventDefault(); offer = e; redraw(); });
window.addEventListener('appinstalled', () => { offer = null; redraw(); });

const installed = () => window.matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;
const isApple = () => /iPhone|iPad|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);

export function installSection(h) {
  const box = h('section', {});
  redraw = () => {
    const button = offer && h('button', { type: 'button', class: 'main', onclick: async () => {
      const current = offer;
      offer = null;
      await current.prompt();
      redraw();
    } }, 'Install app');
    const steps = !offer && isApple() && h('p', {}, 'Tap your browser’s Share button, then “Add to Home Screen.”');
    const show = !installed() && (button || steps);
    box.hidden = !show;
    box.replaceChildren(...(show ? [h('h2', {}, 'Get the app'), h('p', {}, 'Put Flex Vote on your home screen and open it like any other app.'), show] : []));
  };
  redraw();
  return box;
}
