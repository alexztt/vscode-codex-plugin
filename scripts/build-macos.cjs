'use strict';

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

if (process.platform !== 'darwin') throw new Error('macOS 窗口助手必须在 macOS 上构建。');
const root = path.join(__dirname, '..');
const output = path.join(root, 'bin');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-macos-build-'));
try {
  fs.mkdirSync(output, { recursive: true });
  const sources = ['BridgeState.swift', 'WindowBridge.swift', 'main.swift'].map((name) => path.join(__dirname, 'macos', name));
  const binaries = ['arm64', 'x86_64'].map((architecture) => {
    const binary = path.join(temporary, architecture);
    execFileSync('xcrun', ['swiftc', '-swift-version', '5', '-O', '-target', `${architecture}-apple-macosx11.0`, '-o', binary, ...sources], { stdio: 'inherit' });
    return binary;
  });
  const binary = path.join(temporary, 'codex-window-bridge');
  execFileSync('xcrun', ['lipo', '-create', ...binaries, '-output', binary], { stdio: 'inherit' });
  execFileSync('codesign', ['--force', '--sign', '-', '--identifier', 'local.codex-desktop-in-vscode.window-bridge', binary], { stdio: 'inherit' });
  fs.copyFileSync(binary, path.join(output, 'codex-window-bridge'));
  fs.chmodSync(path.join(output, 'codex-window-bridge'), 0o755);
} finally {
  fs.rmSync(temporary, { recursive: true, force: true });
}
