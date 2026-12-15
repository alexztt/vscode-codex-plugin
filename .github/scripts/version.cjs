'use strict';

const fs = require('node:fs');

const { version } = JSON.parse(fs.readFileSync('package.json', 'utf8'));
const match = typeof version === 'string' && /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.exec(version);
const invalidPrerelease = match && match[4] && match[4].split('.').some((part) => /^\d+$/.test(part) && part.length > 1 && part.startsWith('0'));
if (!match || invalidPrerelease) throw new Error('package.json 中的 version 必须是有效的语义化版本号。');
process.stdout.write(version);
