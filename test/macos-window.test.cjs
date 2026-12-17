'use strict';

const assert = require('node:assert/strict');
const { execFileSync, spawn, spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { isDeepStrictEqual } = require('node:util');

const root = path.join(__dirname, '..');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function waitFor(description, condition) {
  const deadline = Date.now() + 15000;
  while (Date.now() < deadline) {
    if (condition()) return;
    await sleep(100);
  }
  throw new Error(`等待超时：${description}`);
}

function start(command, args, env, children) {
  const child = spawn(command, args, { env });
  child.events = [];
  child.errors = '';
  let pending = '';
  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    pending += chunk;
    let end;
    while ((end = pending.indexOf('\n')) !== -1) {
      const line = pending.slice(0, end);
      pending = pending.slice(end + 1);
      if (line) child.events.push(JSON.parse(line));
    }
  });
  child.stderr.on('data', (chunk) => { child.errors += chunk.toString(); });
  child.stdin.on('error', () => {});
  child.on('error', (error) => { child.errors += error.message; });
  children.push(child);
  return child;
}

test('macOS 原生窗口完成定位、隐藏、多窗口转移和崩溃恢复', { skip: process.platform !== 'darwin', timeout: 90000 }, async (t) => {
  const permission = spawnSync('swift', ['-e', 'import ApplicationServices; print(AXIsProcessTrusted())'], { encoding: 'utf8', timeout: 15000 });
  assert.equal(permission.status, 0, permission.stderr);
  if (permission.stdout.trim() !== 'true') {
    t.skip('未授予辅助功能权限，跳过 macOS 原生窗口集成测试');
    return;
  }
  const previousPID = execFileSync('swift', ['-e', 'import AppKit; print(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)'], { encoding: 'utf8' }).trim();
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-macos-window-'));
  const children = [];
  let host;
  t.after(async () => {
    if (host?.exitCode === null) host.stdin.write(`restore:${previousPID}\n`);
    await sleep(200);
    for (const child of children) if (child.exitCode === null) child.kill();
    await sleep(500);
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const suffix = `${process.pid}${Date.now()}`;
  const targetBundle = `local.codex-target-${suffix}`;
  const hostBundle = `local.codex-host-${suffix}`;
  const fixtureBinary = path.join(directory, 'fixture');
  execFileSync('xcrun', ['swiftc', '-swift-version', '5', '-parse-as-library', '-o', fixtureBinary, path.join(__dirname, 'fixtures/macos.swift')]);
  function fixture(name, bundle, mode) {
    const contents = path.join(directory, `${name}.app/Contents`);
    fs.mkdirSync(path.join(contents, 'MacOS'), { recursive: true });
    fs.writeFileSync(path.join(contents, 'Info.plist'), `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>${bundle}</string><key>CFBundleExecutable</key><string>fixture</string><key>CFBundleName</key><string>${name}</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>`);
    const executable = path.join(contents, 'MacOS/fixture');
    fs.copyFileSync(fixtureBinary, executable);
    fs.chmodSync(executable, 0o755);
    return start(executable, [mode], process.env, children);
  }
  const target = fixture('CodexTest', targetBundle, 'target');
  host = fixture('VSCodeTest', hostBundle, 'host');
  await waitFor('测试窗口启动', () => target.events.length && host.events.length);
  const targetPID = target.events.at(-1).pid;
  assert.ok(Number.isInteger(targetPID) && targetPID > 0);
  const inspect = spawnSync('swift', ['-e', `import ApplicationServices
var value: CFTypeRef?
AXUIElementCopyAttributeValue(AXUIElementCreateApplication(${targetPID}), kAXWindowsAttribute as CFString, &value)
let readable = (value as? [AXUIElement] ?? []).contains { window in
    var position: CFTypeRef?
    var size: CFTypeRef?
    return AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success &&
           AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success
}
print(readable)`], { encoding: 'utf8', timeout: 15000 });
  assert.equal(inspect.status, 0, inspect.stderr);
  if (inspect.stdout.trim() !== 'true') {
    t.skip('当前桌面未提供辅助功能窗口的位置和大小，跳过原生窗口集成测试');
    return;
  }
  const original = target.events.at(-1).target.frame;
  let source = fs.readFileSync(path.join(root, 'scripts/macos/WindowBridge.swift'), 'utf8');
  source = source.replace('"com.openai.codex"', JSON.stringify(targetBundle))
    .replace('"com.microsoft.VSCode"', JSON.stringify(hostBundle));
  const bridgeSource = path.join(directory, 'WindowBridge.swift');
  fs.writeFileSync(bridgeSource, source);
  const bridgeBinary = path.join(directory, 'bridge');
  execFileSync('xcrun', ['swiftc', '-swift-version', '5', '-o', bridgeBinary,
    path.join(root, 'scripts/macos/BridgeState.swift'), bridgeSource, path.join(root, 'scripts/macos/main.swift')]);
  const state = path.join(directory, 'state.json');
  function bridge(marker, recover = false) {
    return start(bridgeBinary, [], {
      ...process.env, CODEX_EMBED_MARKER: marker, CODEX_EMBED_HOST_PID: String(process.pid),
      CODEX_EMBED_STATE_PATH: state, CODEX_EMBED_RECOVER: recover ? '1' : '0'
    }, children);
  }
  const readState = () => fs.existsSync(state) ? JSON.parse(fs.readFileSync(state, 'utf8')) : undefined;
  const matches = (name) => isDeepStrictEqual(target.events.at(-1)?.target.frame, host.events.at(-1)?.[name].content);
  const first = bridge('first');
  host.stdin.write('first\n');
  await waitFor('定位第一个编辑区', () => {
    const error = first.events.find((event) => event.type === 'error');
    if (error) throw new Error(error.message);
    return matches('first') && first.events.some((event) => event.type === 'status' && event.message.includes('已连接'));
  }).catch((error) => {
    t.diagnostic(JSON.stringify({ bridge: first.events, errors: first.errors, host: host.events.at(-1), target: target.events.at(-1), state: readState() }));
    throw error;
  });
  first.stdin.write('{"type":"visibility","visible":false}\n');
  await waitFor('离开标签后隐藏 Codex', () => target.events.at(-1).hidden);
  first.stdin.write('{"type":"visibility","visible":true}\n');
  host.stdin.write('first\n');
  await waitFor('返回标签后显示 Codex', () => !target.events.at(-1).hidden).catch((error) => {
    t.diagnostic(JSON.stringify({ bridge: first.events, errors: first.errors, host: host.events.at(-1), target: target.events.at(-1), state: readState() }));
    throw error;
  });
  const second = bridge('second');
  host.stdin.write('second\n');
  await waitFor('第二个窗口接管', () => readState()?.ownerMarker === 'second' && matches('second'));
  const recovery = bridge('other', true);
  await waitFor('拒绝干扰存活所有者的恢复请求', () => recovery.exitCode !== null);
  assert.equal(recovery.exitCode, 1, recovery.errors);
  assert.equal(readState().ownerMarker, 'second');
  first.stdin.end('{"type":"stop"}\n');
  await waitFor('非所有者退出', () => first.exitCode !== null);
  assert.ok(fs.existsSync(state));
  assert.ok(matches('second'));
  second.kill('SIGKILL');
  await waitFor('当前助手崩溃', () => second.signalCode !== null);
  const finalRecovery = bridge('other', true);
  await waitFor('崩溃后恢复', () => finalRecovery.exitCode !== null);
  assert.equal(finalRecovery.exitCode, 0, finalRecovery.events.map((event) => event.message).join('\n'));
  await waitFor('恢复原始窗口位置', () => isDeepStrictEqual(target.events.at(-1).target.frame, original));
  assert.equal(fs.existsSync(state), false);
});
