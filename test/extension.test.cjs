'use strict';

const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

function loadExtension(platform = 'win32') {
  const commands = new Map();
  const panels = [];
  const children = [];
  const errors = [];
  const vscode = {
    ViewColumn: { Active: -1 },
    workspace: { fs: { createDirectory: async () => {} } },
    window: {
      showErrorMessage: (message) => errors.push(message),
      showInformationMessage: () => {},
      createWebviewPanel: () => {
        const panel = {
          visible: true,
          webview: {
            onDidReceiveMessage: (handler) => { panel.onMessage = handler; },
            postMessage: () => {}
          },
          onDidChangeViewState: (handler) => { panel.onView = handler; },
          onDidDispose: (handler) => { panel.onDispose = handler; },
          reveal: () => {},
          dispose: () => { panel.onDispose(); },
          setVisible: (visible) => { panel.visible = visible; panel.onView({ webviewPanel: panel }); }
        };
        panels.push(panel);
        return panel;
      }
    },
    commands: { registerCommand: (name, handler) => { commands.set(name, handler); return { dispose() {} }; } }
  };

  function spawn(_command, _args, options) {
    const child = new EventEmitter();
    child.messages = [];
    child.stdin = new EventEmitter();
    child.stdin.writable = true;
    child.stdin.write = (line) => child.messages.push(JSON.parse(line));
    child.stdin.end = () => { child.stdin.writable = false; queueMicrotask(() => child.emit('exit', 0)); };
    child.stdout = new EventEmitter();
    child.stdout.setEncoding = () => {};
    child.stderr = new EventEmitter();
    child.stderr.resume = () => {};
    child.kill = () => queueMicrotask(() => child.emit('exit', 1));
    child.recoverOnly = options.env.CODEX_EMBED_RECOVER === '1';
    children.push(child);
    if (options.stdio === 'ignore') queueMicrotask(() => child.emit('exit', 0));
    return child;
  }

  const module = { exports: {} };
  const source = fs.readFileSync(path.join(__dirname, '../src/extension.js'), 'utf8');
  const fakeRequire = (name) => {
    if (name === 'vscode') return vscode;
    if (name === 'child_process') return { spawn };
    return require(name);
  };
  vm.runInNewContext(source, {
    module, require: fakeRequire, Buffer, setTimeout, clearTimeout,
    process: { platform, pid: 1234, env: {} }
  }, { filename: 'extension.js' });
  module.exports.activate({ extensionPath: 'C:\\extension', globalStorageUri: { fsPath: 'C:\\state' }, subscriptions: [] });
  return { extension: module.exports, commands, panels, children, errors };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test('面板启动一次助手，切换标签并在关闭时恢复', async () => {
  const env = loadExtension();
  await env.commands.get('codexDesktop.open')();
  const panel = env.panels[0];
  panel.setVisible(true);
  await settle();
  await settle();
  panel.onMessage({ type: 'ready' });
  await settle();
  assert.equal(env.children.length, 1, 'ready 和可见事件不能重复启动助手');

  const child = env.children[0];
  panel.setVisible(false);
  panel.setVisible(true);
  assert.deepEqual(child.messages.slice(-2), [
    { type: 'visibility', visible: false },
    { type: 'visibility', visible: true }
  ]);
  await env.commands.get('codexDesktop.restore')();
  assert.deepEqual(child.messages.at(-1), { type: 'stop' });
  assert.equal(env.errors.length, 0);
  await env.extension.deactivate();
});

test('非 Windows 系统明确拒绝启动窗口助手', async () => {
  const env = loadExtension('linux');
  await env.commands.get('codexDesktop.open')();
  assert.equal(env.panels.length, 0);
  assert.equal(env.children.length, 0);
  assert.match(env.errors[0], /仅支持 Windows/);
});

test('窗口助手异常退出时尝试恢复已保存的窗口状态', async () => {
  const env = loadExtension();
  await env.commands.get('codexDesktop.open')();
  env.panels[0].onMessage({ type: 'ready' });
  await settle();
  await settle();
  env.children[0].emit('exit', 1);
  await settle();
  await settle();
  assert.equal(env.children.length, 2);
  assert.equal(env.children[1].recoverOnly, true);
  await env.extension.deactivate();
});
