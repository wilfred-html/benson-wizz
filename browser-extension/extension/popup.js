// Shows whether the Benson app is connected and whether it can use the current page.
const RELEASES_URL = 'https://github.com/kenveroworks/benson/releases/latest';

const PAGE_NOTES = {
  ok: 'Benson can use this page.',
  sensitive_site: 'Benson does not read or act on bank and password manager sites.',
  restricted_page: 'The browser keeps extensions off this page.',
  incognito: 'Benson does not act in private windows.',
  no_tab: ''
};

function show(state) {
  const title = document.getElementById('title');
  const detail = document.getElementById('detail');
  const page = document.getElementById('page');
  const dot = document.getElementById('dot');
  dot.classList.toggle('on', state.connected);
  if (state.connected) {
    title.textContent = 'Connected to Benson';
    detail.textContent = 'Benson uses pages through their buttons and fields, without moving your pointer.';
  } else if (state.hostMissing) {
    title.textContent = 'Benson is not installed';
    detail.textContent = 'This extension works with the Benson app for Mac. ';
    const link = document.createElement('a');
    link.href = RELEASES_URL;
    link.target = '_blank';
    link.textContent = 'Get Benson';
    detail.append(link);
  } else if (state.hostRunning) {
    title.textContent = 'Waiting for Benson';
    detail.textContent = 'Open the Benson app on this Mac to connect.';
  } else {
    title.textContent = 'Not connected';
    detail.textContent = 'The extension tries again by itself.';
  }
  page.textContent = state.connected ? (PAGE_NOTES[state.page] ?? '') : '';
}

chrome.runtime.sendMessage({ type: 'popupStatus' }).then(show, () => {
  show({ connected: false, hostRunning: false, hostMissing: false, page: 'unknown' });
});
