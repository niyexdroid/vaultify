// Browser extension bridge: the popup, which is the whole extension. There is
// no service worker and no content script: the popup asks the host and injects
// one fill function into the tab the user invoked it on. One approved entry is
// held in memory for the length of one fill and never stored.

import { ask, errorText, registrableDomain } from './bridge.js';

const domainText = document.getElementById('domain') as HTMLDivElement;
const fillButton = document.getElementById('fill') as HTMLButtonElement;
const codeButton = document.getElementById('code') as HTMLButtonElement;
const status = document.getElementById('status') as HTMLDivElement;

let tabId: number | undefined;
let domain: string | null = null;

// Browser extension bridge: the page the user is on, reduced to its
// registrable domain. Nothing else about the page is read or kept.
async function init(): Promise<void> {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  tabId = tab?.id;
  domain = tab?.url ? registrableDomain(tab.url) : null;
  if (domain === null) {
    domainText.textContent = 'Not a website';
    say('Open a site to fill a login for it.');
    fillButton.disabled = true;
    codeButton.disabled = true;
    return;
  }
  domainText.textContent = domain;
}

function say(text: string): void {
  status.textContent = text;
}

function busy(on: boolean): void {
  fillButton.disabled = on;
  codeButton.disabled = on;
  if (on) say('Waiting for you to approve this in Vaultify…');
}

// Browser extension bridge: fill the login form. Vaultify raises its own
// approval prompt first; this runs only after the user said yes there.
fillButton.addEventListener('click', async () => {
  if (domain === null || tabId === undefined) return;
  busy(true);
  const reply = await ask('lookup', domain);
  busy(false);
  if (reply.ok !== true || !reply.password) {
    say(errorText(reply.error));
    return;
  }
  const [result] = await chrome.scripting.executeScript({
    target: { tabId },
    args: [reply.username ?? '', reply.password],
    func: fillForm,
  });
  say(result?.result === true ? 'Filled.' : 'No login form found on the page.');
});

// Browser extension bridge: show the current two-factor code. Vaultify sends
// only the six digits for the current window, never the secret, so the
// extension cannot generate future codes.
codeButton.addEventListener('click', async () => {
  if (domain === null) return;
  busy(true);
  const reply = await ask('totp', domain);
  busy(false);
  if (reply.ok !== true || !reply.code) {
    say(errorText(reply.error));
    return;
  }
  status.innerHTML = '';
  const code = document.createElement('div');
  code.className = 'code';
  code.textContent = reply.code;
  const left = document.createElement('div');
  left.textContent = `${reply.secondsLeft ?? 0}s left`;
  status.append(code, left);
});

// Browser extension bridge: the injected filler. It is serialised into the
// page by chrome.scripting, so it must stay self-contained — no imports and
// no closure over anything here. Returns true when it found a password field.
function fillForm(username: string, password: string): boolean {
  const passwordField = document.querySelector<HTMLInputElement>(
    'input[type="password"]:not([disabled]):not([readonly])',
  );
  if (passwordField === null) return false;
  const form = passwordField.form;
  const scope: ParentNode = form ?? document;
  const userField = scope.querySelector<HTMLInputElement>(
    'input[type="email"], input[type="text"], input[name*="user" i], input[autocomplete="username"]',
  );
  const set = (field: HTMLInputElement | null, value: string): void => {
    if (field === null || value === '') return;
    field.focus();
    field.value = value;
    // Sites built on React and friends only notice a value set through an
    // event, so fire both of the ones they listen for.
    field.dispatchEvent(new Event('input', { bubbles: true }));
    field.dispatchEvent(new Event('change', { bubbles: true }));
  };
  set(userField, username);
  set(passwordField, password);
  passwordField.focus();
  return true;
}

void init();
