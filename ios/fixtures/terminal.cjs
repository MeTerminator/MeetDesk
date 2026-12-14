// Run after prepare.sh with node ios/fixtures/terminal.cjs. Use the bundled xterm
// parser without mounting its renderer or connecting to a remote process.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const {Terminal} = require('../../.build/ios/terminal/xterm.js');

async function check() {
  const html = fs.readFileSync(path.join(__dirname, '../console.html'), 'utf8');
  const script = html.split('<body><script>')[1].split('onresize=')[0];
  const sent = [];
  class Headless extends Terminal { open() {} }
  const api = vm.runInNewContext(script + '\nactive = get(1); ({get, out, cursorKey, freezeSessions})', {
    Terminal: Headless, atob,
    document: {createElement: () => ({}), body: {append() {}}},
    webkit: {messageHandlers: {bridge: {postMessage: message => sent.push(message.input)}}}
  });
  const output = (text, replay) => api.out(1, Buffer.from(text).toString('base64'), replay);
  const flush = () => new Promise(resolve => api.get(1).write('', resolve));
  output('\x1b[5n', true);
  await flush();
  assert.deepEqual(sent, []);
  output('\x1b[5n', false);
  await flush();
  assert.deepEqual(sent, ['\x1b[0n']);
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.at(-1), '\x1b[A');
  output('\x1b[?1h');
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.at(-1), '\x1bOA');
  api.cursorKey(2, 'A');
  api.freezeSessions();
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.length, 3);
  api.get(1).dispose();
}
check().catch(error => { console.error(error); process.exitCode = 1; });
