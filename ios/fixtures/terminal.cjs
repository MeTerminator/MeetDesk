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
  const sent = [], reports = [];
  class Headless extends Terminal { open() {} }
  const api = vm.runInNewContext(script + '\nactive = get(1); ({get, out, cursorKey, freezeSessions})', {
    Terminal: Headless, atob, window: {initialTerminal: {id: 1, font: 14}},
    document: {createElement: () => ({}), body: {append() {}}},
    webkit: {messageHandlers: {bridge: {postMessage: message => {
      if (message.report) reports.push([message.id, message.report]);
      else sent.push(message.input);
    }}}}
  });
  const output = (text, replay) => api.out(1, Buffer.from(text).toString('base64'), replay);
  const flush = () => new Promise(resolve => api.get(1).write('', resolve));
  output('\x1b[5n', true);
  await flush();
  assert.deepEqual(sent, []);
  assert.deepEqual(reports, []);
  output('\x1b[5n', false);
  await flush();
  assert.deepEqual(reports.splice(0), [[1, '\x1b[0n']]);
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.at(-1), '\x1b[A');
  output('\x1b[?1h');
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.at(-1), '\x1bOA');
  api.cursorKey(2, 'A');
  const other = api.get(2);
  const background = async (text, replay = false) => {
    api.out(2, Buffer.from(text).toString('base64'), replay);
    await new Promise(resolve => other.write('', resolve));
  };
  await background('\x1b[5n', true);
  assert.deepEqual(reports, []);
  await background('\x1b[5n\x1b[6n\x1b[c\x1b[>c');
  assert.equal(reports.length, 4);
  assert.deepEqual(reports.slice(0, 2), [[2, '\x1b[0n'], [2, '\x1b[1;1R']]);
  assert.match(reports[2][1], /^\x1b\[\?[\d;]+c$/);
  assert.match(reports[3][1], /^\x1b\[>[\d;]+c$/);
  other.input('hidden text');
  other.input('\x1b[A');
  other.input('\x1b[0n\r');
  assert.equal(reports.length, 4);
  api.freezeSessions();
  await background('\x1b[5n');
  assert.equal(reports.length, 4);
  other.dispose();
  api.cursorKey(1, 'A');
  await flush();
  assert.equal(sent.length, 2);
  api.get(1).dispose();
}
check().catch(error => { console.error(error); process.exitCode = 1; });
