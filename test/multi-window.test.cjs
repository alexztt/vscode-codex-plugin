'use strict';

const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { isDeepStrictEqual } = require('node:util');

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
  const overrides = `function Find-CodexWindows {
  $process = Get-Process -Id ([int]$env:TEST_TARGET_PID)
  @{ window = [IntPtr][long]$env:TEST_FIRST_TARGET; process = $process }
  if (Test-Path -LiteralPath $env:TEST_SECOND_TARGET_AVAILABLE) {
    @{ window = [IntPtr][long]$env:TEST_SECOND_TARGET; process = $process }
  }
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

function startBridge(fixture, marker, { recover = false } = {}) {
  const { script, state, directory, foreground, secondTargetAvailable, windows, children } = fixture;
  const bootstrap = '$source = [System.IO.File]::ReadAllText($env:TEST_SCRIPT, [System.Text.Encoding]::UTF8); ' +
    '& ([ScriptBlock]::Create($source)) -Marker $env:TEST_MARKER -HostPid ([int]$env:TEST_HOST_PID) ' +
    '-StatePath $env:TEST_STATE -BindingsPath $env:TEST_BINDINGS -Recover:($env:TEST_RECOVER -eq "1")';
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
      TEST_BINDINGS: directory,
      TEST_RECOVER: recover ? '1' : '0',
      TEST_FOREGROUND: foreground,
      TEST_FIRST_TARGET: String(windows.firstTarget.handle),
      TEST_SECOND_TARGET: String(windows.secondTarget.handle),
      TEST_SECOND_TARGET_AVAILABLE: secondTargetAvailable,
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
  if (!recover) child.stdin.write('{"type":"visibility","visible":true}\n');
  children.push(child);
  return child;
}

function stopBridge(child) {
  if (!child.exited) child.stdin.end('{"type":"stop"}\n');
}

async function createFixture(t, { multipleTargets = true } = {}) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-multi-window-'));
  const status = path.join(directory, 'windows.json');
  const state = path.join(directory, 'state.json');
  const foreground = path.join(directory, 'foreground.txt');
  const secondTargetAvailable = path.join(directory, 'second-target-available');
  const moveSecondHost = path.join(directory, 'move-second-host');
  const children = [];
  const fixture = spawn('powershell.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-File', path.join(__dirname, 'fixtures/windows.ps1'),
    '-StatusPath', status, '-MoveSecondHostPath', moveSecondHost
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
  if (multipleTargets) fs.writeFileSync(secondTargetAvailable, '');
  const script = createTestBridge(directory, `CodexWindowTest${process.pid}${Date.now()}`);
  return { directory, status, state, foreground, secondTargetAvailable, moveSecondHost, windows, children, script };
}

async function waitForExit(child, description) {
  await waitFor(description, () => child.exited);
}

function checkBridge(child) {
  const error = child.events.find((event) => event.type === 'error');
  if (error || child.exited) {
    throw new Error(error?.message || `窗口助手提前退出：${child.exitCodeSeen} ${child.errors}`);
  }
}

async function waitForPlacement(fixture, child, host, target) {
  await waitFor(`${target} 与 ${host} 的位置一致`, () => {
    checkBridge(child);
    const now = readJson(fixture.status);
    return isDeepStrictEqual(now[target].rect, now[host].rect)
      && now[target].aboveHost && !now[target].topmost;
  });
}

test('多个 VS Code 窗口各自定位和恢复对应的 Codex 窗口', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t);
  const { foreground, moveSecondHost, status, windows } = fixture;
  const first = startBridge(fixture, 'first');
  await waitForPlacement(fixture, first, 'first', 'firstTarget');
  assert.deepEqual(readJson(status).secondTarget.rect, windows.secondTarget.rect);

  writeForeground(foreground, windows.second.handle);
  const second = startBridge(fixture, 'second');
  await waitForPlacement(fixture, second, 'second', 'secondTarget');
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);

  writeForeground(foreground, windows.firstTarget.handle);
  await waitForPlacement(fixture, first, 'first', 'firstTarget');
  fs.writeFileSync(moveSecondHost, '');
  await waitFor('第二个宿主移到不同的位置', () => !isDeepStrictEqual(readJson(status).second.rect, windows.second.rect));
  await sleep(600);
  checkBridge(second);
  assert.deepEqual(readJson(status).secondTarget.rect, windows.second.rect);

  writeForeground(foreground, windows.secondTarget.handle);
  await waitForPlacement(fixture, second, 'second', 'secondTarget');
  await sleep(600);
  checkBridge(first);
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);

  stopBridge(first);
  await waitForExit(first, '第一个窗口助手退出');
  assert.equal(first.exitCodeSeen, 0, first.errors);
  await waitFor('第一个 Codex 窗口恢复', () => isDeepStrictEqual(readJson(status).firstTarget.rect, windows.firstTarget.rect));
  await waitForPlacement(fixture, second, 'second', 'secondTarget');

  stopBridge(second);
  await waitForExit(second, '第二个窗口助手退出');
  assert.equal(second.exitCodeSeen, 0, second.errors);
  await waitFor('第二个 Codex 窗口恢复', () => isDeepStrictEqual(readJson(status).secondTarget.rect, windows.secondTarget.rect));
});

test('只有一个可用的 Codex 窗口时，第二个 VS Code 窗口等待新窗口', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t, { multipleTargets: false });
  const { foreground, status, windows } = fixture;
  const first = startBridge(fixture, 'first');
  await waitForPlacement(fixture, first, 'first', 'firstTarget');

  writeForeground(foreground, windows.second.handle);
  const second = startBridge(fixture, 'second');
  await waitFor('第二个窗口助手反馈连接状态', () => {
    checkBridge(second);
    return second.events.some((event) => event.type === 'status' && /可用|已连接/.test(event.message));
  });
  await sleep(600);
  checkBridge(first);
  checkBridge(second);
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);
  assert.deepEqual(readJson(status).secondTarget.rect, windows.secondTarget.rect);
  assert.ok(second.events.some((event) => event.type === 'status' && event.message.includes('可用')),
    '第二个窗口应提示等待可用的 Codex 窗口');

  fs.writeFileSync(fixture.secondTargetAvailable, '');
  await waitForPlacement(fixture, second, 'second', 'secondTarget');
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);

  stopBridge(second);
  await waitForExit(second, '第二个窗口助手退出');
  assert.equal(second.exitCodeSeen, 0, second.errors);
  await waitFor('新 Codex 窗口恢复到绑定之前的位置', () => isDeepStrictEqual(readJson(status).secondTarget.rect, windows.secondTarget.rect));
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);
  stopBridge(first);
  await waitForExit(first, '第一个窗口助手退出');
  assert.equal(first.exitCodeSeen, 0, first.errors);
});

test('恢复异常退出的窗口助手只恢复它自己的 Codex 窗口', { skip: process.platform !== 'win32', timeout: 45000 }, async (t) => {
  const fixture = await createFixture(t);
  const { foreground, status, windows } = fixture;
  const first = startBridge(fixture, 'first');
  await waitForPlacement(fixture, first, 'first', 'firstTarget');

  writeForeground(foreground, windows.second.handle);
  const second = startBridge(fixture, 'second');
  await waitForPlacement(fixture, second, 'second', 'secondTarget');

  second.kill();
  await waitForExit(second, '第二个窗口助手异常退出');

  const unrelatedRecovery = startBridge(fixture, 'first', { recover: true });
  await waitForExit(unrelatedRecovery, '第一个窗口的恢复助手退出');
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);
  assert.deepEqual(readJson(status).secondTarget.rect, windows.second.rect);

  const recovery = startBridge(fixture, 'second', { recover: true });
  await waitForExit(recovery, '第二个窗口的恢复助手退出');
  assert.equal(recovery.exitCodeSeen, 0, recovery.events.find((event) => event.type === 'error')?.message || recovery.errors);
  await waitFor('恢复第二个 Codex 窗口', () => isDeepStrictEqual(readJson(status).secondTarget.rect, windows.secondTarget.rect));
  assert.deepEqual(readJson(status).firstTarget.rect, windows.first.rect);

  writeForeground(foreground, windows.firstTarget.handle);
  await waitForPlacement(fixture, first, 'first', 'firstTarget');

  writeForeground(foreground, windows.second.handle);
  const replacement = startBridge(fixture, 'second');
  await waitForPlacement(fixture, replacement, 'second', 'secondTarget');

  stopBridge(replacement);
  stopBridge(first);
  await waitForExit(replacement, '重新连接的窗口助手退出');
  await waitForExit(first, '第一个窗口助手退出');
  assert.equal(replacement.exitCodeSeen, 0, replacement.errors);
  assert.equal(first.exitCodeSeen, 0, first.errors);
  await waitFor('两个 Codex 窗口各自恢复', () => {
    const now = readJson(status);
    return isDeepStrictEqual(now.firstTarget.rect, windows.firstTarget.rect)
      && isDeepStrictEqual(now.secondTarget.rect, windows.secondTarget.rect);
  });
});
