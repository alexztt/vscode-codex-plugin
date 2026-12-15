'use strict';

const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(description, condition, timeout = 15000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    try {
      const result = condition();
      if (result) return result;
    } catch (error) {
      if (error.code !== 'ENOENT' && !(error instanceof SyntaxError)) throw error;
    }
    await sleep(100);
  }
  throw new Error(`等待超时：${description}`);
}

function readJson(file) {
  return JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
}

function writeForeground(file, hwnd) {
  fs.writeFileSync(file, String(hwnd));
}

function createTestBridge(directory, mutexName) {
  let source = fs.readFileSync(path.join(__dirname, '../scripts/window-bridge.ps1'), 'utf8');
  const nativeForeground = '[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();';
  assert.ok(source.includes(nativeForeground), '无法隔离测试中的前台窗口');
  source = source.replace(nativeForeground, `public static IntPtr GetForegroundWindow() {
    try { long value; return long.TryParse(System.IO.File.ReadAllText(Environment.GetEnvironmentVariable("TEST_FOREGROUND")), out value) ? new IntPtr(value) : IntPtr.Zero; }
    catch { return IntPtr.Zero; }
  }`);
  assert.ok(source.includes('Local\\CodexDesktopInVSCode'), '无法隔离测试互斥锁');
  source = source.replace('Local\\CodexDesktopInVSCode', `Local\\${mutexName}`);
  const overrides = `function Find-CodexWindow {
  return @{ window = [IntPtr][long]$env:TEST_TARGET; process = (Get-Process -Id ([int]$env:TEST_TARGET_PID)) }
}
function Find-HostDocument([string]$Name) {
  $handle = if ($Name -eq 'first') { [long]$env:TEST_FIRST } else { [long]$env:TEST_SECOND }
  return @{ window = [IntPtr]$handle; document = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$handle) }
}
`;
  const marker = '$mutex = New-Object System.Threading.Mutex';
  assert.ok(source.includes(marker), '无法隔离测试中的外部窗口');
  source = source.replace(marker, `${overrides}\n${marker}`);
  const script = path.join(directory, 'bridge.ps1');
  fs.writeFileSync(script, source, 'utf8');
  return script;
}

function startBridge(script, marker, state, foreground, windows, children, recover = false) {
  const bootstrap = '$source = [System.IO.File]::ReadAllText($env:TEST_SCRIPT, [System.Text.Encoding]::UTF8); ' +
    '& ([ScriptBlock]::Create($source)) -Marker $env:TEST_MARKER -HostPid ([int]$env:TEST_HOST_PID) ' +
    '-StatePath $env:TEST_STATE -Recover:($env:TEST_RECOVER -eq "1")';
  const child = spawn('powershell.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', Buffer.from(bootstrap, 'utf16le').toString('base64')
  ], {
    windowsHide: true,
    env: {
      ...process.env,
      TEST_SCRIPT: script,
      TEST_MARKER: marker,
      TEST_HOST_PID: String(process.pid),
      TEST_STATE: state,
      TEST_RECOVER: recover ? '1' : '0',
      TEST_FOREGROUND: foreground,
      TEST_TARGET: String(windows.target.handle),
      TEST_TARGET_PID: String(windows.processId),
      TEST_FIRST: String(windows.first.handle),
      TEST_SECOND: String(windows.second.handle)
    }
  });
  child.events = [];
  child.errors = '';
  child.exited = false;
  let buffer = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) !== -1) {
      const line = buffer.slice(0, end).trim();
      buffer = buffer.slice(end + 1);
      if (line) {
        try { child.events.push(JSON.parse(line)); } catch { child.errors += line; }
      }
    }
  });
  child.stderr.on('data', (chunk) => { child.errors += chunk.toString(); });
  child.on('exit', (code) => { child.exited = true; child.exitCodeSeen = code; });
  child.stdin.on('error', () => {});
  children.push(child);
  return child;
}

function stopBridge(child) {
  if (!child.exited) child.stdin.end('{"type":"stop"}\n');
}

async function createFixture(t) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-multi-window-'));
  const status = path.join(directory, 'windows.json');
  const state = path.join(directory, 'state.json');
  const foreground = path.join(directory, 'foreground.txt');
  const children = [];
  const fixture = spawn('powershell.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-File', path.join(__dirname, 'fixtures/windows.ps1'), '-StatusPath', status
  ], { windowsHide: true });
  children.push(fixture);
  fixture.stderr.resume();
  fixture.stdout.resume();
  t.after(async () => {
    for (const child of children) if (child.exitCode === null) child.kill();
    await sleep(300);
    for (const name of fs.readdirSync(directory)) {
      const file = path.join(directory, name);
      if (fs.statSync(file).isFile()) fs.unlinkSync(file);
    }
    fs.rmdirSync(directory);
  });
  const windows = await waitFor('测试窗口启动', () => readJson(status));
  writeForeground(foreground, windows.first.handle);
  const script = createTestBridge(directory, `CodexWindowTest${process.pid}${Date.now()}`);
  return { directory, status, state, foreground, windows, children, script };
}

test('多个 VS Code 窗口可以转移同一个 Codex 窗口，并在最后关闭时恢复', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t);
  const { script, state, foreground, status, windows, children } = fixture;
  const original = windows.target.rect;
  const first = startBridge(script, 'first', state, foreground, windows, children);
  await waitFor('第一个窗口连接', () => first.events.some((event) => event.type === 'status' && event.message.includes('已连接')));
  await waitFor('第一个窗口定位 Codex', () => {
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.first.rect);
  });

  const second = startBridge(script, 'second', state, foreground, windows, children);
  await waitFor('第二个窗口连接或报错', () => second.events.length || second.exited);
  assert.equal(second.events.find((event) => event.type === 'error'), undefined, '第二个窗口不应被全局锁拒绝');
  assert.equal(second.exited, false, '第二个窗口应继续等待焦点');

  writeForeground(foreground, windows.second.handle);
  await waitFor('Codex 转移到第二个窗口', () => {
    const error = second.events.find((event) => event.type === 'error');
    if (error) throw new Error(`第二个窗口错误：${error.message}`);
    if (second.exited) throw new Error(`第二个窗口提前退出：${second.exitCodeSeen} ${second.errors}`);
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.second.rect);
  });
  assert.equal(readJson(status).target.topmost, false);
  writeForeground(foreground, windows.target.handle);
  await sleep(600);
  assert.deepEqual(readJson(status).target.rect, readJson(status).second.rect, '操作 Codex 时应留在当前窗口');
  const recovery = startBridge(script, 'other', state, foreground, windows, children, true);
  await waitFor('其他窗口的恢复请求结束', () => recovery.exited);
  assert.equal(recovery.exitCodeSeen, 1, '其他窗口仍在使用时不能恢复独立窗口');
  assert.equal(readJson(state).ownerMarker, 'second');
  assert.deepEqual(readJson(status).target.rect, readJson(status).second.rect);

  writeForeground(foreground, windows.first.handle);
  await waitFor('Codex 转回第一个窗口', () => {
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.first.rect);
  });
  writeForeground(foreground, windows.second.handle);
  await waitFor('Codex 再次转移到第二个窗口', () => {
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.second.rect);
  });

  stopBridge(first);
  await waitFor('非当前窗口退出', () => first.exited);
  assert.ok(fs.existsSync(state), '关闭非当前窗口不能删除恢复记录');
  assert.deepEqual(readJson(status).target.rect, readJson(status).second.rect);

  stopBridge(second);
  await waitFor('当前窗口退出', () => second.exited);
  await waitFor('原始位置恢复', () => JSON.stringify(readJson(status).target.rect) === JSON.stringify(original));
  assert.equal(fs.existsSync(state), false);
});

test('当前窗口助手崩溃后，关闭剩余窗口仍恢复 Codex 原始位置', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t);
  const { script, state, foreground, status, windows, children } = fixture;
  const original = windows.target.rect;
  const first = startBridge(script, 'first', state, foreground, windows, children);
  await waitFor('第一个窗口持有 Codex', () => readJson(state).ownerMarker === 'first');
  const second = startBridge(script, 'second', state, foreground, windows, children);
  await waitFor('第二个窗口连接', () => second.events.some((event) => event.type === 'status'));
  writeForeground(foreground, windows.second.handle);
  await waitFor('第二个窗口持有 Codex', () => readJson(state).ownerMarker === 'second');
  await waitFor('Codex 已转移', () => {
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.second.rect);
  });

  writeForeground(foreground, windows.target.handle);
  second.kill();
  await waitFor('当前窗口助手退出', () => second.exited);
  stopBridge(first);
  await waitFor('剩余窗口退出', () => first.exited);
  await waitFor('崩溃后恢复原始位置', () => JSON.stringify(readJson(status).target.rect) === JSON.stringify(original), 4000);
  assert.equal(fs.existsSync(state), false);
});

test('当前窗口助手崩溃后，另一个窗口可以接管并最终恢复 Codex', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t);
  const { script, state, foreground, status, windows, children } = fixture;
  const original = windows.target.rect;
  const first = startBridge(script, 'first', state, foreground, windows, children);
  await waitFor('第一个窗口持有 Codex', () => readJson(state).ownerMarker === 'first');
  const second = startBridge(script, 'second', state, foreground, windows, children);
  await waitFor('第二个窗口连接', () => second.events.some((event) => event.type === 'status'));
  writeForeground(foreground, windows.second.handle);
  await waitFor('第二个窗口持有 Codex', () => readJson(state).ownerMarker === 'second');
  second.kill();
  await waitFor('当前窗口助手退出', () => second.exited);

  writeForeground(foreground, windows.first.handle);
  await waitFor('剩余窗口接管 Codex', () => readJson(state).ownerMarker === 'first');
  await waitFor('Codex 回到剩余窗口', () => {
    const now = readJson(status);
    return JSON.stringify(now.target.rect) === JSON.stringify(now.first.rect);
  });
  stopBridge(first);
  await waitFor('剩余窗口退出', () => first.exited);
  await waitFor('恢复原始位置', () => JSON.stringify(readJson(status).target.rect) === JSON.stringify(original));
  assert.equal(fs.existsSync(state), false);
});
