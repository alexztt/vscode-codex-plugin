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
  const views = [];
  const children = [];
  const errors = [];
  const posts = [];
  const vscode = {
    ViewColumn: { Active: -1 },
    TreeItemCollapsibleState: { None: 0 },
    workspace: { fs: { createDirectory: async () => {} } },
    window: {
      showErrorMessage: (message) => errors.push(message),
      showInformationMessage: () => {},
      createTreeView: (id, options) => {
        const view = {
          id,
          provider: options.treeDataProvider,
          visible: false,
          onDidChangeVisibility: (handler) => { view.onVisibility = handler; return { dispose() {} }; },
          setVisible: (visible) => { view.visible = visible; view.onVisibility({ visible }); },
          dispose() {}
        };
        views.push(view);
        return view;
      },
      createWebviewPanel: () => {
        const panel = {
          visible: true,
          webview: {
            onDidReceiveMessage: (handler) => { panel.onMessage = handler; },
            postMessage: (message) => posts.push(message)
          },
          onDidChangeViewState: (handler) => { panel.onView = handler; },
          onDidDispose: (handler) => { panel.onDispose = handler; },
          revealCount: 0,
          reveal: () => { panel.revealCount++; },
          dispose: () => { panel.onDispose(); },
          setVisible: (visible) => { panel.visible = visible; panel.onView({ webviewPanel: panel }); }
        };
        panels.push(panel);
        return panel;
      }
    },
    commands: { registerCommand: (name, handler) => { commands.set(name, handler); return { dispose() {} }; } }
  };

  function spawn(command, args, options) {
    const child = new EventEmitter();
    child.command = command;
    child.args = args;
    child.options = options;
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
  return { extension: module.exports, commands, panels, views, children, errors, posts };
}

const settle = () => new Promise((resolve) => setImmediate(resolve));

test('活动栏图标关联可用的 Codex 启动视图', () => {
  const root = path.join(__dirname, '..');
  const manifest = JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
  const container = manifest.contributes.viewsContainers?.activitybar?.find((entry) => entry.id === 'codexDesktopActivity');
  assert.ok(container, 'VS Code 活动栏必须注册 Codex 入口');
  assert.ok(manifest.contributes.views?.[container.id]?.some((view) => view.id === 'codexDesktopLauncher'));
  assert.ok(manifest.activationEvents.includes('onView:codexDesktopLauncher'));
  assert.match(fs.readFileSync(path.join(root, container.icon), 'utf8'), /<svg\b/);
});

test('显示活动栏视图时打开 Codex，并在再次选择时复用标签', async () => {
  const env = loadExtension();
  assert.equal(env.views.length, 1, '扩展必须注册活动栏启动视图');
  const view = env.views[0];
  assert.equal(view.id, 'codexDesktopLauncher');
  assert.equal(env.panels.length, 0, '未打开入口时不应创建标签');
  view.setVisible(true);
  await settle();
  assert.equal(env.panels.length, 1, '选择活动栏图标应打开 Codex 标签');
  view.setVisible(false);
  view.setVisible(true);
  await settle();
  assert.equal(env.panels.length, 1, '重复选择不应创建重复标签');
  assert.equal(env.panels[0].revealCount, 1);
  const item = view.provider.getChildren()[0];
  assert.equal(item.command.command, 'codexDesktop.open');
  assert.equal(typeof env.commands.get(item.command.command), 'function');
  env.panels[0].dispose();
  await env.commands.get(item.command.command)();
  assert.equal(env.panels.length, 2, '保持侧栏打开时，启动项也应能重新打开标签');
  env.panels[1].dispose();
  await env.extension.deactivate();
});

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

test('不支持的系统明确拒绝启动窗口助手', async () => {
  const env = loadExtension('linux');
  await env.commands.get('codexDesktop.open')();
  assert.equal(env.panels.length, 0);
  assert.equal(env.children.length, 0);
  assert.match(env.errors[0], /Windows 和 macOS/);
});

test('macOS 启动打包的原生助手，并复用可见性和停止协议', async () => {
  const env = loadExtension('darwin');
  await env.commands.get('codexDesktop.open')();
  assert.equal(env.panels.length, 1);
  const panel = env.panels[0];
  panel.onMessage({ type: 'ready' });
  await settle();
  const child = env.children[0];
  assert.match(child.command, /bin[\\/]codex-window-bridge$/);
  assert.equal(child.options.env.CODEX_EMBED_HOST_PID, '1234');
  assert.match(child.options.env.CODEX_EMBED_MARKER, /^codex-desktop-host-/);
  panel.setVisible(false);
  panel.setVisible(true);
  assert.deepEqual(child.messages.slice(-2), [
    { type: 'visibility', visible: false },
    { type: 'visibility', visible: true }
  ]);
  await env.commands.get('codexDesktop.restore')();
  assert.deepEqual(child.messages.at(-1), { type: 'stop' });
  await env.extension.deactivate();
});

test('macOS 恢复命令可在没有标签时启动恢复助手', async () => {
  const env = loadExtension('darwin');
  await env.commands.get('codexDesktop.restore')();
  assert.equal(env.children.length, 1);
  assert.match(env.children[0].command, /bin[\\/]codex-window-bridge$/);
  assert.equal(env.children[0].recoverOnly, true);
});

test('macOS 助手缺失时给出安装和源码构建说明', async () => {
  const env = loadExtension('darwin');
  await env.commands.get('codexDesktop.open')();
  assert.equal(env.panels.length, 1);
  env.panels[0].onMessage({ type: 'ready' });
  await settle();
  env.children[0].emit('error', Object.assign(new Error('spawn ENOENT'), { code: 'ENOENT' }));
  await settle();
  assert.match(env.errors.join('\n'), /macOS/);
  assert.match(env.errors.join('\n'), /npm run build:macos/);
  assert.match(env.posts.at(-1).message, /npm run build:macos/);
  assert.equal(env.children[1].recoverOnly, true);
  await env.extension.deactivate();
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

test('窗口助手意外以零退出码结束时清除已连接状态', async () => {
  const env = loadExtension('darwin');
  await env.commands.get('codexDesktop.open')();
  env.panels[0].onMessage({ type: 'ready' });
  await settle();
  const child = env.children[0];
  child.stdout.emit('data', '{"type":"status","message":"已连接 Codex。"}\n');
  assert.equal(env.posts.at(-1).message, '已连接 Codex。');
  child.emit('exit', 0);
  await settle();
  assert.equal(env.posts.at(-1).type, 'error');
  assert.match(env.posts.at(-1).message, /窗口助手已退出/);
  await env.extension.deactivate();
});
