const { spawn } = require('node:child_process');
const { resolve } = require('node:path');

const binary = process.argv[2];
if (!binary) {
    console.error('Usage: node loopback-check.cjs /path/to/LanCast.app/Contents/MacOS/LanCast');
    process.exit(2);
}

const host = spawn(resolve(binary), ['--self-test'], { stdio: ['ignore', 'pipe', 'inherit'] });
const timeout = setTimeout(() => finish(1), 20_000);
let check;
let pending = '';
let finished = false;

function finish(code) {
    if (finished) return;
    finished = true;
    clearTimeout(timeout);
    check?.kill();
    host.kill();
    process.exitCode = code;
}

host.on('error', () => finish(1));
host.on('exit', () => finish(1));
host.stdout.on('data', chunk => {
    if (check || finished) return;
    pending += chunk;
    const end = pending.indexOf('\n');
    if (end < 0) return;
    const args = process.argv.includes('--play') ? ['--loopback', '--play'] : ['--loopback'];
    check = spawn(resolve(__dirname, 'receiver-check'), args, { stdio: ['pipe', 'inherit', 'inherit'] });
    check.on('error', () => finish(1));
    check.stdin.on('error', () => finish(1));
    check.on('exit', code => finish(code ?? 1));
    check.stdin.end(pending.slice(0, end + 1));
});
