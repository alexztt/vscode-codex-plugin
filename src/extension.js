'use strict';

const vscode = require('vscode');
const { spawn } = require('child_process');
const { randomBytes } = require('crypto');
const path = require('path');

let currentPanel;
let bridge;
let stopping = Promise.resolve();
let starting;
let extensionContext;

function send(child, message) {
  if (child && child.stdin && child.stdin.writable) {
    child.stdin.write(`${JSON.stringify(message)}\n`);
  }
}

function launchBridge({ marker = '', recoverOnly = false, stdio }) {
  const options = {
    windowsHide: true,
    stdio,
    env: {
      ...process.env,
      CODEX_EMBED_SCRIPT: path.join(extensionContext.extensionPath, 'scripts', 'window-bridge.ps1'),
      CODEX_EMBED_MARKER: marker,
      CODEX_EMBED_HOST_PID: String(process.pid),
      CODEX_EMBED_STATE_PATH: statePath(),
      CODEX_EMBED_RECOVER: recoverOnly ? '1' : '0'
    }
  };
  if (process.platform === 'darwin') {
    return spawn(path.join(extensionContext.extensionPath, 'bin', 'codex-window-bridge'), [], options);
  }
  const bootstrap = '$source = [System.IO.File]::ReadAllText($env:CODEX_EMBED_SCRIPT, [System.Text.Encoding]::UTF8); ' +
    '& ([ScriptBlock]::Create($source)) -Marker $env:CODEX_EMBED_MARKER ' +
    '-HostPid ([int]$env:CODEX_EMBED_HOST_PID) -StatePath $env:CODEX_EMBED_STATE_PATH ' +
    '-Recover:($env:CODEX_EMBED_RECOVER -eq "1")';
  return spawn('powershell.exe', [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand',
    Buffer.from(bootstrap, 'utf16le').toString('base64')
  ], options);
}

function statePath() {
  return path.join(extensionContext.globalStorageUri.fsPath, 'window-state.json');
}

async function recover() {
  await vscode.workspace.fs.createDirectory(extensionContext.globalStorageUri);
  return new Promise((resolve) => {
    const child = launchBridge({ recoverOnly: true, stdio: 'ignore' });
    child.once('error', () => resolve(false));
    child.once('exit', (code) => resolve(code === 0));
  });
}

function stopBridge() {
  const session = bridge;
  if (!session) return stopping;
  bridge = undefined;
  session.expected = true;
  send(session.child, { type: 'stop' });
  session.child.stdin.end();
  stopping = (async () => {
    let timeout;
    const code = await Promise.race([
      session.exit,
      new Promise((resolve) => { timeout = setTimeout(() => resolve(null), 10000); })
    ]);
    clearTimeout(timeout);
    if (code === null) {
      session.child.kill();
      await session.exit;
    }
    if (code === null || code !== 0) {
      const restored = await recover();
      if (!restored) vscode.window.showErrorMessage('Codex 窗口恢复失败；请运行“Codex 桌面：恢复独立窗口”重试。');
    }
  })();
  return stopping;
}

async function startBridge(panel, marker) {
  await stopBridge();
  if (currentPanel !== panel || !panel.visible) return;
  await vscode.workspace.fs.createDirectory(extensionContext.globalStorageUri);
  if (currentPanel !== panel) return;

  const child = launchBridge({ marker, stdio: ['pipe', 'pipe', 'pipe'] });
  const session = { child, expected: false };
  session.exit = new Promise((resolve) => {
    child.once('exit', resolve);
    child.once('error', () => resolve(-1));
  });
  bridge = session;
  child.stdin.on('error', () => {});
  let pending = '';

  child.stdout.setEncoding('utf8');
  child.stdout.on('data', (data) => {
    pending += data;
    let end;
    while ((end = pending.indexOf('\n')) !== -1) {
      const line = pending.slice(0, end).trim();
      pending = pending.slice(end + 1);
      if (!line) continue;
      try {
        const event = JSON.parse(line);
        if (currentPanel === panel) panel.webview.postMessage(event);
        if (event.type === 'error' && currentPanel === panel) {
          session.errorReported = true;
          vscode.window.showErrorMessage(`Codex 桌面：${event.message}`);
        }
      } catch {}
    }
  });
  child.stderr.resume();
  child.on('error', async (error) => {
    if (bridge === session) bridge = undefined;
    session.errorReported = true;
    if (currentPanel === panel) {
      const message = process.platform === 'darwin' && error.code === 'ENOENT'
        ? 'macOS 窗口助手缺失，请重新安装扩展；从源码运行时请先执行 npm run build:macos。'
        : `无法启动 ${process.platform === 'darwin' ? 'macOS' : 'Windows'} 窗口助手：${error.message}`;
      panel.webview.postMessage({ type: 'error', message });
      vscode.window.showErrorMessage(`Codex 桌面：${message}`);
    }
    if (!session.expected) await recover().catch(() => false);
  });
  child.once('exit', async (code) => {
    if (bridge === session) bridge = undefined;
    if (!session.expected) {
      if (code !== 0) await recover();
      if (currentPanel === panel && !session.errorReported) {
        panel.webview.postMessage({ type: 'error', message: '窗口助手已退出；请检查 Codex 是否仍在运行，然后重新连接。' });
      }
    }
  });
  send(child, { type: 'visibility', visible: panel.visible });
}

function scheduleStart(panel, marker) {
  if (starting) {
    return starting.then(() => {
      if (currentPanel === panel && panel.visible && !bridge) return scheduleStart(panel, marker);
    });
  }
  starting = startBridge(panel, marker)
    .catch((error) => vscode.window.showErrorMessage(`Codex 桌面：${error.message}`))
    .finally(() => { starting = undefined; });
  return starting;
}

function panelHtml(panel, marker) {
  const nonce = randomBytes(16).toString('hex');
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-${nonce}';">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
    html, body { margin: 0; width: 100%; height: 100%; }
    body { color: var(--vscode-foreground); background: var(--vscode-editor-background); font-family: var(--vscode-font-family); }
    main { box-sizing: border-box; width: 100%; height: 100%; display: grid; place-items: center; text-align: center; padding: 24px; }
    p { max-width: 36em; line-height: 1.6; }
    button { color: var(--vscode-button-foreground); background: var(--vscode-button-background); border: 0; padding: 8px 14px; cursor: pointer; }
    button:hover { background: var(--vscode-button-hoverBackground); }
  </style>
</head>
<body>
  <main role="region" aria-label="${marker}">
    <div><h2>Codex 桌面</h2><p id="status">正在连接已运行的 Codex 桌面窗口……</p><button id="retry">重新连接</button></div>
  </main>
  <script nonce="${nonce}">
    const vscode = acquireVsCodeApi();
    document.getElementById('retry').addEventListener('click', () => vscode.postMessage({ type: 'retry' }));
    window.addEventListener('message', ({ data }) => {
      if (data.type === 'status' || data.type === 'error') document.getElementById('status').textContent = data.message;
    });
    vscode.postMessage({ type: 'ready' });
  </script>
</body></html>`;
}

async function openPanel() {
  if (process.platform !== 'win32' && process.platform !== 'darwin') {
    vscode.window.showErrorMessage('Codex 桌面嵌入目前仅支持 Windows 和 macOS。');
    return;
  }
  if (currentPanel) {
    currentPanel.reveal();
    return;
  }
  const marker = `codex-desktop-host-${randomBytes(12).toString('hex')}`;
  const panel = vscode.window.createWebviewPanel('codexDesktop', 'Codex 桌面', vscode.ViewColumn.Active, {
    enableScripts: true,
    retainContextWhenHidden: true
  });
  currentPanel = panel;
  panel.webview.html = panelHtml(panel, marker);
  panel.webview.onDidReceiveMessage((message) => {
    if (message.type === 'retry' || (message.type === 'ready' && !bridge)) {
      scheduleStart(panel, marker);
    }
  });
  panel.onDidChangeViewState(({ webviewPanel }) => {
    send(bridge && bridge.child, { type: 'visibility', visible: webviewPanel.visible });
    if (webviewPanel.visible && !bridge && !starting) scheduleStart(panel, marker);
  });
  panel.onDidDispose(() => {
    if (currentPanel === panel) currentPanel = undefined;
    stopBridge();
  });
}

function activate(context) {
  extensionContext = context;
  context.subscriptions.push(
    vscode.commands.registerCommand('codexDesktop.open', openPanel),
    vscode.commands.registerCommand('codexDesktop.restore', async () => {
      if (currentPanel) {
        currentPanel.dispose();
        await stopping;
      } else if (process.platform === 'win32' || process.platform === 'darwin') {
        const restored = await recover();
        vscode.window.showInformationMessage(restored ? '已尝试恢复 Codex 独立窗口。' : '无法恢复 Codex 窗口，请确认应用仍在运行。');
      }
    })
  );

  const launcher = vscode.window.createTreeView('codexDesktopLauncher', {
    treeDataProvider: {
      getChildren: () => [{
        label: '打开 Codex 桌面',
        collapsibleState: vscode.TreeItemCollapsibleState.None,
        command: { command: 'codexDesktop.open', title: '打开 Codex 桌面' }
      }],
      getTreeItem: (item) => item
    }
  });
  const openFromLauncher = () => {
    openPanel().catch((error) => vscode.window.showErrorMessage(`Codex 桌面：${error.message}`));
  };
  context.subscriptions.push(launcher, launcher.onDidChangeVisibility(({ visible }) => {
    if (visible) openFromLauncher();
  }));
  if (launcher.visible) openFromLauncher();
}

async function deactivate() {
  await stopBridge();
}

module.exports = { activate, deactivate };
