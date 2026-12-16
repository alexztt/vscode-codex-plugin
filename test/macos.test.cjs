'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const root = path.join(__dirname, '..');

test('macOS 原生状态管理验证所有权、文件锁和失败恢复', { skip: process.platform !== 'darwin', timeout: 60000 }, (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-macos-state-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const executable = path.join(directory, 'state-tests');
  const compile = spawnSync('xcrun', [
    'swiftc', '-swift-version', '5', '-o', executable,
    path.join(root, 'scripts/macos/BridgeState.swift'),
    path.join(__dirname, 'macos-state.test.swift')
  ], { encoding: 'utf8', timeout: 45000 });
  assert.equal(compile.status, 0, compile.stderr);
  const result = spawnSync(executable, [], { encoding: 'utf8', timeout: 10000 });
  assert.equal(result.status, 0, result.stderr || result.stdout);
  assert.match(result.stdout, /原生状态测试全部通过/);
});

test('macOS 助手构建为已签名的通用二进制并校验启动参数', { skip: process.platform !== 'darwin', timeout: 120000 }, () => {
  const build = spawnSync(process.execPath, [path.join(root, 'scripts/build-macos.cjs')], {
    cwd: root, encoding: 'utf8', timeout: 100000
  });
  assert.equal(build.status, 0, build.stderr || build.stdout);
  const executable = path.join(root, 'bin/codex-window-bridge');
  const architectures = spawnSync('lipo', ['-archs', executable], { encoding: 'utf8' });
  assert.equal(architectures.status, 0, architectures.stderr);
  assert.match(architectures.stdout, /arm64/);
  assert.match(architectures.stdout, /x86_64/);
  const signature = spawnSync('codesign', ['--verify', '--strict', executable], { encoding: 'utf8' });
  assert.equal(signature.status, 0, signature.stderr);
  const result = spawnSync(executable, [], {
    encoding: 'utf8', timeout: 5000,
    env: { ...process.env, CODEX_EMBED_STATE_PATH: '', CODEX_EMBED_MARKER: '', CODEX_EMBED_HOST_PID: '' }
  });
  assert.equal(result.status, 1, result.stderr || result.stdout);
  const event = JSON.parse(result.stdout.trim());
  assert.equal(event.type, 'error');
  assert.match(event.message, /必要参数/);
});
