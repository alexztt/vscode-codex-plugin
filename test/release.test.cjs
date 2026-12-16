'use strict';

const assert = require('node:assert/strict');
const { execFileSync, spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');

const script = path.resolve(__dirname, '../.github/scripts/release.sh');
const bash = process.platform === 'win32'
  ? path.resolve(execFileSync('git', ['--exec-path'], { encoding: 'utf8' }).trim(), '../../../bin/bash.exe')
  : 'bash';

const fakeGitHub = `#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const crypto = require('node:crypto');
const path = require('node:path');
const args = process.argv.slice(2);
const file = process.env.TEST_GH_STATE;
const state = JSON.parse(fs.readFileSync(file, 'utf8'));
fs.appendFileSync(process.env.TEST_COMMAND_LOG, 'gh ' + args.join(' ') + '\\n');
function save() { fs.writeFileSync(file, JSON.stringify(state)); }
function asset(file) {
  const bytes = fs.readFileSync(file);
  return { name: path.basename(file), state: 'uploaded', size: bytes.length, digest: 'sha256:' + crypto.createHash('sha256').update(bytes).digest('hex') };
}
if (args[0] === 'api') {
  if (state.apiError) { process.stderr.write('gh: ' + state.apiError + ' (HTTP ' + state.apiError + ')\\n'); process.exit(1); }
  if (args[1] === 'graphql') {
    const fields = {};
    for (let i = 2; i < args.length; i++) if (args[i] === '-f') { const field = args[++i]; const index = field.indexOf('='); fields[field.slice(0, index)] = field.slice(index + 1); }
    const [owner, name] = process.env.GITHUB_REPOSITORY.split('/');
    if (fields.owner !== owner || fields.name !== name || !fields.tag) { process.stderr.write('Unexpected GraphQL variables\\n'); process.exit(2); }
    const release = state.release && state.release.tag_name === fields.tag ? { databaseId: 1 } : null;
    process.stdout.write(JSON.stringify(state.graphqlError ? { data: { repository: null }, errors: [{ message: 'Access denied' }] } : { data: { repository: { release } } }));
  } else if (/\\/releases\\/tags\\//.test(args[1]) && state.release && !state.release.draft) {
    process.stdout.write(JSON.stringify(state.release));
  } else if (/\\/releases\\/1$/.test(args[1]) && state.release) {
    process.stdout.write(JSON.stringify(state.release));
  } else { process.stderr.write('gh: Not Found (HTTP 404)\\n'); process.exit(1); }
} else if (args[0] === 'release' && args[1] === 'create') {
  state.release = { tag_name: args[2], target_commitish: args[args.indexOf('--target') + 1], draft: args.includes('--draft'), prerelease: args.includes('--prerelease'), assets: [asset(args[3])] };
  save();
} else if (args[0] === 'release' && args[1] === 'upload') {
  state.release.assets.push(asset(args[3])); save();
} else if (args[0] === 'release' && args[1] === 'edit') {
  state.release.draft = false; save();
} else { process.stderr.write('Unexpected gh invocation\\n'); process.exit(2); }
`;

function git(cwd, args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
}

function fixture(t, version = '0.2.0') {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'codex-release-test-'));
  t.after(() => {
    const tempRoot = fs.realpathSync(os.tmpdir());
    const resolved = fs.realpathSync(directory);
    assert.equal(path.dirname(resolved).toLowerCase(), tempRoot.toLowerCase());
    assert.match(path.basename(resolved), /^codex-release-test-/);
    fs.rmSync(resolved, { recursive: true, force: true });
  });
  const bin = path.join(directory, 'bin');
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(bin, 'codex-window-bridge'), 'simulated native helper', { mode: 0o755 });
  git(directory, ['init', '-q', '--initial-branch=main']);
  fs.writeFileSync(path.join(directory, 'package.json'), JSON.stringify({ version }));
  git(directory, ['add', 'package.json']);
  git(directory, ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false', '-c', `core.hooksPath=${path.join(directory, 'no-hooks')}`, 'commit', '-q', '-m', 'fixture']);
  const commit = git(directory, ['rev-parse', 'HEAD']);
  git(directory, ['remote', 'add', 'origin', path.join(directory, '.git')]);
  const state = path.join(directory, 'github.json');
  const log = path.join(directory, 'commands.log');
  fs.writeFileSync(state, JSON.stringify({ release: null }));
  fs.writeFileSync(log, '');
  fs.writeFileSync(path.join(bin, 'gh'), fakeGitHub, { mode: 0o755 });
  fs.writeFileSync(path.join(bin, 'npm'), '#!/bin/sh\nprintf "npm %s\\n" "$*" >> "$TEST_COMMAND_LOG"\n', { mode: 0o755 });
  fs.writeFileSync(path.join(bin, 'npx'), '#!/bin/sh\nprintf "npx %s\\n" "$*" >> "$TEST_COMMAND_LOG"\nprintf "simulated vsix bytes\\n" > "codex-desktop-in-vscode-$TEST_VERSION.vsix"\n', { mode: 0o755 });
  const env = {
    ...process.env,
    PATH: `${bin}${path.delimiter}${process.env.PATH}`,
    GITHUB_REPOSITORY: 'test-owner/test-repo',
    GITHUB_SHA: commit,
    TEST_VERSION: version,
    TEST_GH_STATE: state,
    TEST_COMMAND_LOG: log
  };
  return { directory, state, log, commit, env };
}

function runRelease(context) {
  return spawnSync(bash, [script.replace(/\\/g, '/')], {
    cwd: context.directory,
    env: context.env,
    encoding: 'utf8',
    timeout: 30000
  });
}

test('新版本通过测试后创建包含 VSIX 的正式 Release', (t) => {
  const context = fixture(t);
  const result = runRelease(context);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  const release = JSON.parse(fs.readFileSync(context.state, 'utf8')).release;
  assert.equal(release.tag_name, 'v0.2.0');
  assert.equal(release.target_commitish, context.commit);
  assert.equal(release.draft, false);
  assert.equal(release.assets.length, 1);
  assert.equal(release.assets[0].name, 'codex-desktop-in-vscode-0.2.0.vsix');
  assert.match(release.assets[0].digest, /^sha256:[a-f0-9]{64}$/);
  const commands = fs.readFileSync(context.log, 'utf8');
  assert.match(commands, /npm test/);
  assert.match(commands, /npx .*@vscode\/vsce@4\.1\.1/);
  assert.match(commands, /gh release create .*--draft/);
});

test('缺少 macOS 助手时拒绝构建或发布不完整的 VSIX', (t) => {
  const context = fixture(t);
  fs.unlinkSync(path.join(context.directory, 'bin/codex-window-bridge'));
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /macOS 窗口助手/);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npx |release create|release upload/);
});

test('已发布且包含安装包的版本不会重复构建或修改', (t) => {
  const context = fixture(t, '0.1.1');
  const release = { tag_name: 'v0.1.1', draft: false, prerelease: false, target_commitish: 'older', assets: [{ name: 'codex-desktop-in-vscode-0.1.1.vsix', state: 'uploaded' }] };
  fs.writeFileSync(context.state, JSON.stringify({ release }));
  const result = runRelease(context);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  assert.deepEqual(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, release);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create|release upload|release edit/);
});

test('已存在的标签指向其他提交时拒绝发布', (t) => {
  const context = fixture(t);
  git(context.directory, ['tag', 'v0.2.0', context.commit]);
  fs.writeFileSync(path.join(context.directory, 'next.txt'), 'new commit');
  git(context.directory, ['add', 'next.txt']);
  git(context.directory, ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false', '-c', `core.hooksPath=${path.join(context.directory, 'no-hooks')}`, 'commit', '-q', '-m', 'next']);
  context.env.GITHUB_SHA = git(context.directory, ['rev-parse', 'HEAD']);
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /标签 v0\.2\.0 指向其他提交/);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create/);
});

test('远端新增但本地尚未获取的冲突标签不会被用于发布', (t) => {
  const context = fixture(t);
  const remote = path.join(context.directory, 'remote.git');
  git(context.directory, ['init', '-q', '--bare', remote]);
  git(context.directory, ['remote', 'set-url', 'origin', remote]);
  git(context.directory, ['push', '-q', 'origin', 'HEAD:refs/heads/main']);
  git(context.directory, ['--git-dir', remote, 'tag', 'v0.2.0', context.commit]);
  fs.writeFileSync(path.join(context.directory, 'next.txt'), 'new commit');
  git(context.directory, ['add', 'next.txt']);
  git(context.directory, ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', '-c', 'commit.gpgsign=false', '-c', `core.hooksPath=${path.join(context.directory, 'no-hooks')}`, 'commit', '-q', '-m', 'next']);
  context.env.GITHUB_SHA = git(context.directory, ['rev-parse', 'HEAD']);
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /标签 v0\.2\.0 指向其他提交/);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create/);
});

test('远端附注标签指向当前提交时可以发布', (t) => {
  const context = fixture(t);
  git(context.directory, ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'tag', '-a', 'v0.2.0', '-m', 'fixture', context.commit]);
  const result = runRelease(context);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  const release = JSON.parse(fs.readFileSync(context.state, 'utf8')).release;
  assert.equal(release.target_commitish, context.commit);
  assert.equal(release.draft, false);
});

test('无法检查远端标签时不会继续发布', (t) => {
  const context = fixture(t);
  git(context.directory, ['remote', 'set-url', 'origin', path.join(context.directory, 'missing-remote.git')]);
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create/);
});

test('GitHub 查询失败时不会误认为版本不存在', (t) => {
  const context = fixture(t);
  fs.writeFileSync(context.state, JSON.stringify({ release: null, apiError: 403 }));
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /HTTP 403/);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create/);
});

test('GitHub GraphQL 返回错误时不会创建版本', (t) => {
  const context = fixture(t);
  fs.writeFileSync(context.state, JSON.stringify({ release: null, graphqlError: true }));
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /无法查询 GitHub Release/);
  assert.equal(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, null);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /npm |npx |release create/);
});

test('未完成的草稿在目标提交一致时补齐安装包并发布', (t) => {
  const context = fixture(t);
  fs.writeFileSync(context.state, JSON.stringify({ release: { tag_name: 'v0.2.0', draft: true, prerelease: false, target_commitish: context.commit, assets: [] } }));
  const result = runRelease(context);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  const release = JSON.parse(fs.readFileSync(context.state, 'utf8')).release;
  assert.equal(release.draft, false);
  assert.equal(release.assets.length, 1);
  assert.equal(release.assets[0].name, 'codex-desktop-in-vscode-0.2.0.vsix');
  assert.match(fs.readFileSync(context.log, 'utf8'), /release upload/);
});

test('草稿附件校验值不同则保留草稿并停止', (t) => {
  const context = fixture(t);
  const asset = { name: 'codex-desktop-in-vscode-0.2.0.vsix', state: 'uploaded', digest: `sha256:${'0'.repeat(64)}` };
  fs.writeFileSync(context.state, JSON.stringify({ release: { tag_name: 'v0.2.0', draft: true, prerelease: false, target_commitish: context.commit, assets: [asset] } }));
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /校验值不匹配/);
  const release = JSON.parse(fs.readFileSync(context.state, 'utf8')).release;
  assert.equal(release.draft, true);
  assert.deepEqual(release.assets, [asset]);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /release edit|release upload/);
});

test('草稿的预发布状态不匹配时不会上传附件', (t) => {
  const context = fixture(t);
  const release = { tag_name: 'v0.2.0', draft: true, prerelease: true, target_commitish: context.commit, assets: [] };
  fs.writeFileSync(context.state, JSON.stringify({ release }));
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /预发布状态与版本号不一致/);
  assert.deepEqual(JSON.parse(fs.readFileSync(context.state, 'utf8')).release, release);
  assert.doesNotMatch(fs.readFileSync(context.log, 'utf8'), /release upload|release edit/);
});

test('预发布版本创建为 GitHub prerelease', (t) => {
  const context = fixture(t, '0.3.0-beta.1');
  const result = runRelease(context);
  assert.equal(result.status, 0, result.stderr || result.stdout);
  const release = JSON.parse(fs.readFileSync(context.state, 'utf8')).release;
  assert.equal(release.tag_name, 'v0.3.0-beta.1');
  assert.equal(release.prerelease, true);
  assert.equal(release.draft, false);
});

test('无效的版本号不会触发 GitHub 操作', (t) => {
  const context = fixture(t, '0.2.01');
  const result = runRelease(context);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /有效的语义化版本号/);
  assert.equal(fs.readFileSync(context.log, 'utf8'), '');
});
