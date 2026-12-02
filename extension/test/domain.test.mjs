// Browser extension bridge: the only non-trivial logic in the extension is
// reducing a page URL to its registrable domain, so that is what is tested.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { registrableDomain } from '../dist/bridge.js';

test('reduces a host to its registrable domain', () => {
  assert.equal(registrableDomain('https://github.com/login'), 'github.com');
  assert.equal(registrableDomain('https://login.example.com/?a=b'), 'example.com');
  assert.equal(registrableDomain('https://a.b.c.example.com/'), 'example.com');
  assert.equal(registrableDomain('https://LOGIN.Example.COM/'), 'example.com');
  assert.equal(registrableDomain('https://login.example.co.uk/'), 'example.co.uk');
  assert.equal(registrableDomain('https://example.co.uk/'), 'example.co.uk');
});

test('refuses anything that cannot own an entry', () => {
  assert.equal(registrableDomain('about:blank'), null);
  assert.equal(registrableDomain('file:///c:/tmp/login.html'), null);
  assert.equal(registrableDomain('chrome://extensions'), null);
  assert.equal(registrableDomain('https://localhost/'), null);
  assert.equal(registrableDomain('https://127.0.0.1:8080/'), null);
  assert.equal(registrableDomain('not a url'), null);
});
