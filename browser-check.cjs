const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { createInterface } = require('node:readline');
const { resolve } = require('node:path');
const { mkdtempSync, rmSync, writeFileSync } = require('node:fs');
const { networkInterfaces, tmpdir } = require('node:os');
const { chromium, webkit, devices } = require(process.env.LANCAST_PLAYWRIGHT || 'playwright');

const markerFrequencies = [1597, 3163, 5849];

function makeMarker(file) {
    const frames = 48000;
    const bytes = Buffer.alloc(44 + frames * 2);
    bytes.write('RIFF'); bytes.writeUInt32LE(bytes.length - 8, 4);
    bytes.write('WAVEfmt ', 8); bytes.writeUInt32LE(16, 16);
    bytes.writeUInt16LE(1, 20); bytes.writeUInt16LE(1, 22);
    bytes.writeUInt32LE(48000, 24); bytes.writeUInt32LE(96000, 28);
    bytes.writeUInt16LE(2, 32); bytes.writeUInt16LE(16, 34);
    bytes.write('data', 36); bytes.writeUInt32LE(frames * 2, 40);
    for (let i = 0; i < frames; i++) {
        const sample = markerFrequencies.reduce((total, frequency) => total + Math.sin(2 * Math.PI * frequency * i / 48000), 0);
        bytes.writeInt16LE(Math.round(2450 * sample), 44 + i * 2);
    }
    writeFileSync(file, bytes);
}

async function checkForegroundJitter(browser, receiver) {
    const page = await browser.newPage();
    const errors = [];
    page.on('pageerror', error => errors.push(error));
    await page.addInitScript(() => {
        window.observed = { connections:0 };
        window.WebSocket = class extends WebSocket {
            set onmessage(handler) {
                if (!new URL(this.url).pathname.endsWith('/stream')) { super.onmessage = handler; return; }
                window.socket = this;
                window.observed = { connections:window.observed.connections + 1, packets:0, sound:0, gaps:0, maxGap:0 };
                let received = 0, timer;
                const queue = [];
                const pump = () => {
                    timer = undefined;
                    if (this.readyState !== WebSocket.OPEN) { queue.length = 0; return; }
                    while (queue[0]?.due <= performance.now()) handler(queue.shift().event);
                    if (queue.length) timer = setTimeout(pump, Math.max(1, queue[0].due - performance.now()));
                };
                super.onmessage = event => {
                    const now = performance.now();
                    const burst = ++received % 48 < 3;
                    const due = now + 275 + (burst && received > 10 ? 20 : 0);
                    queue.push({ event, due:Math.max(queue.at(-1)?.due ?? 0, due) });
                    if (!timer) pump();
                };
            }
        };
        const start = AudioBufferSourceNode.prototype.start;
        AudioBufferSourceNode.prototype.start = function (when, offset = 0) {
            start.call(this, when, offset);
            const observed = window.observed;
            const gap = when - observed.end;
            if (gap > 0.001) { observed.gaps++; observed.maxGap = Math.max(gap, observed.maxGap); }
            observed.end = when + (this.buffer.duration - offset) / this.playbackRate.value;
            observed.packets++;
            if (this.buffer.getChannelData(0).some(sample => Math.abs(sample) > 0.05)) observed.sound++;
        };
    });
    await page.goto(receiver.href);
    await page.getByText('前台模式', { exact:true }).click();
    await page.getByRole('button', { name:'开始收听' }).click();
    await page.waitForFunction(() => window.observed.packets >= 155, null, { timeout:10000 });
    const first = await page.evaluate(() => ({ ...window.observed, reserve:window.lancastAudio.outputCorrection }));
    const late = Number(await page.locator('#late').textContent());
    console.log('Foreground delayed delivery:', { ...first, late });
    assert.ok(first.sound > 0 && first.reserve > 0 && first.reserve <= 120);
    assert.equal(first.gaps, 0);
    assert.equal(late, 0);
    await page.evaluate(() => window.socket.close());
    await page.waitForFunction(() => window.observed.connections === 2 && window.observed.packets >= 35);
    assert.equal(await page.locator('#status').textContent(), '正在收听');
    assert.equal(await page.locator('#late').textContent(), '0');
    await page.getByRole('button', { name:'停止收听' }).click();
    const stopped = await page.evaluate(() => window.observed.packets);
    await page.waitForTimeout(350);
    assert.equal(await page.evaluate(() => window.observed.packets), stopped);
    assert.deepEqual(errors, []);
}

async function checkForegroundCalibration(browser, receiver) {
    const windowsEdge = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/148.0.0.0 Safari/537.36 Edg/148.0.0.0';
    const devices = await Promise.all([browser.newPage({ userAgent:windowsEdge }), browser.newPage()]);
    const errors = [];
    await Promise.all(devices.map(async page => {
        page.on('pageerror', error => errors.push(error));
        await page.addInitScript(() => {
            window.foregroundProbeFrames = 0;
            const start = AudioBufferSourceNode.prototype.start;
            AudioBufferSourceNode.prototype.start = function (...args) {
                start.apply(this, args);
                const samples = this.buffer.getChannelData(0);
                if (samples.length < 200) return;
                const power = frequency => {
                    let a = 0, b = 0;
                    const step = 2 * Math.PI * frequency / this.buffer.sampleRate;
                    for (let i = 0; i < samples.length; i++) {
                        a += samples[i] * Math.cos(i * step);
                        b += samples[i] * Math.sin(i * step);
                    }
                    return Math.hypot(a, b) / samples.length;
                };
                if (power(1810) > 0.045 && power(880) < 0.03) window.foregroundProbeFrames++;
            };
        });
        await page.goto(receiver.href);
        await page.getByText('前台模式', { exact:true }).click();
        await page.getByRole('button', { name:'开始收听' }).click();
    }));
    const [target, other] = devices;
    await target.waitForFunction(() => window.lancastAudio.outputCorrection === -24 && window.foregroundProbeFrames >= 3);
    await target.waitForTimeout(3200);
    assert.equal(await target.locator('#adjust').isDisabled(), true);
    assert.equal(await target.locator('#late').textContent(), '0');
    assert.equal(await other.evaluate(() => window.foregroundProbeFrames), 0);
    assert.equal(await other.evaluate(() => window.lancastAudio.outputCorrection), 0);
    assert.deepEqual(errors, []);
    console.log('Foreground calibration: correction and probe reached only the Windows Edge profile.');
}

async function run() {
    const executable = resolve(process.argv[2]);
    const useSystem = process.argv.includes('--system');
    const usePlayer = process.argv.includes('--player');
    const useForegroundCalibration = process.argv.includes('--foreground-calibration');
    const host = spawn(executable, ['--self-test', ...(useSystem ? ['--system', '--monitor'] : []),
        ...(usePlayer ? ['--demo-player'] : []), ...(useForegroundCalibration ? ['--foreground-calibration-test'] : [])], {
        stdio: ['ignore', 'pipe', 'pipe'],
    });
    let monitorSignal = false;
    host.stderr.on('data', bytes => {
        if (String(bytes).includes('Mac output mixer rendered audio')) monitorSignal = true;
        process.stderr.write(bytes);
    });
    const browsers = [];
    let audio;
    let scratch;
    try {
        const lines = createInterface({ input: host.stdout });
        const [url] = await Promise.race([
            once(lines, 'line'),
            once(host, 'exit').then(([code]) => { throw Error('Host exited: ' + code); }),
            new Promise((_, reject) => setTimeout(() => reject(Error('Host startup timed out')), 15000).unref()),
        ]);
        const address = Object.entries(networkInterfaces()).filter(([name]) => name.startsWith('en'))
            .flatMap(([, interfaces]) => interfaces).find(iface => iface.family === 'IPv4' && !iface.internal);
        const receiver = new URL(url);
        if (address) receiver.hostname = address.address;
        console.log('Network path:', address ? 'Mac LAN IPv4' : 'loopback');
        assert.equal((await fetch(new URL('/', receiver))).status, 404);
        if (useForegroundCalibration || process.argv.includes('--foreground-jitter')) {
            const browser = await chromium.launch({ executablePath:process.env.LANCAST_EDGE, args:['--mute-audio'] });
            browsers.push(browser);
            if (useForegroundCalibration) await checkForegroundCalibration(browser, receiver);
            else await checkForegroundJitter(browser, receiver);
            return;
        }
        const configs = [
            ['Chromium desktop', chromium, { viewport: { width: 1366, height: 768 } }],
            ['Chromium Android profile', chromium, devices['Pixel 7']],
            ['WebKit iPhone profile', webkit, devices['iPhone 15']],
            ['WebKit iPad profile', webkit, devices['iPad Pro 11']],
        ];
        if (useSystem) configs.splice(1);
        const pages = await Promise.all(configs.map(async ([label, browserType, options]) => {
            const browser = await browserType.launch(useSystem ? { args:['--mute-audio'] } : {});
            browsers.push(browser);
            const context = await browser.newContext(options);
            const page = await context.newPage();
            const errors = [];
            page.on('pageerror', error => errors.push(error));
            await page.addInitScript(({ silent, markerFrequencies }) => {
                window.observed = { packets: 0, sound: 0, marker: 0 };
                const start = AudioBufferSourceNode.prototype.start;
                const connect = AudioBufferSourceNode.prototype.connect;
                if (silent) AudioBufferSourceNode.prototype.connect = function (destination) {
                    const gain = this.context.createGain();
                    gain.gain.value = 0;
                    gain.connect(destination);
                    return connect.call(this, gain);
                };
                AudioBufferSourceNode.prototype.start = function (...args) {
                    start.apply(this, args);
                    window.observed.packets++;
                    const samples = this.buffer.getChannelData(0);
                    let peak = 0;
                    for (const sample of samples) peak = Math.max(peak, Math.abs(sample));
                    window.observed.peak = Math.max(window.observed.peak || 0, peak);
                    if (peak > 0.05) window.observed.sound++;
                    if (!silent) return;
                    const matched = markerFrequencies.every(frequency => {
                        let cosine = 0, sine = 0;
                        const omega = 2 * Math.PI * frequency / this.buffer.sampleRate;
                        for (let i = 0; i < samples.length; i++) {
                            const sample = samples[i] * (0.5 - 0.5 * Math.cos(2 * Math.PI * i / samples.length));
                            cosine += Math.cos(omega * i) * sample;
                            sine += Math.sin(omega * i) * sample;
                        }
                        return 4 * Math.hypot(cosine, sine) / samples.length > 0.038;
                    });
                    if (matched) window.observed.marker++;
                };
            }, { silent:useSystem, markerFrequencies });
            await page.goto(receiver.href);
            assert.equal(await page.getByRole('radio', { name:'后台模式' }).isChecked(), true);
            await page.getByText('前台模式', { exact:true }).click();
            assert.equal(await page.getByRole('radio', { name:'前台模式' }).isChecked(), true);
            await page.getByRole('button', { name: '开始收听' }).click();
            return { label, browser, page, errors };
        }));
        let livePage;
        let liveBaseline;
        const liveEnergy = page => page.evaluate(async () => {
            const receiver = window.rtc?.getReceivers()[0];
            if (!receiver) return null;
            const audio = [...(await receiver.getStats()).values()].find(report => report.type === 'inbound-rtp');
            return audio?.jitterBufferEmittedCount > 48_000 ? audio.totalAudioEnergy : null;
        });
        if (useSystem) {
            await pages[0].page.waitForFunction(() => window.observed.packets >= 30);
            assert.equal(await pages[0].page.evaluate(() => window.observed.marker), 0);
            livePage = await pages[0].browser.newPage();
            await livePage.addInitScript(() => {
                window.RTCPeerConnection = class extends RTCPeerConnection {
                    constructor(...args) { super(...args); window.rtc = this; }
                };
            });
            await livePage.goto(receiver.href);
            await livePage.getByRole('button', { name:'开始收听' }).click();
            await livePage.getByText(/^正在收听/).waitFor({ timeout:15000 });
            for (let attempt = 0; attempt < 20; attempt++) {
                liveBaseline = await liveEnergy(livePage);
                if (Number.isFinite(liveBaseline)) break;
                await livePage.waitForTimeout(150);
            }
            assert.ok(Number.isFinite(liveBaseline), 'No native audio before the test marker');
            scratch = mkdtempSync(resolve(tmpdir(), 'lancast-test-'));
            const marker = resolve(scratch, 'marker.wav');
            makeMarker(marker);
            audio = spawn('afplay', [marker]);
        }
        await Promise.all(pages.map(async ({ label, page, errors }) => {
            await page.waitForFunction(system => window.observed.packets >= 90 &&
                (system ? window.observed.marker >= 5 : window.observed.sound > 0), useSystem, { timeout: 10000 });
            assert.equal(await page.locator('#status').textContent(), '正在收听');
            assert.equal(await page.evaluate(() => document.body.scrollWidth <= innerWidth), true);
            assert.ok(await page.evaluate(() => {
                const rect = id => document.querySelector(id).getBoundingClientRect();
                return rect('.transport').bottom <= rect('#listen').top && rect('#listen').right < rect('.volume').left
                    && rect('#listen').height >= 44 && rect('#volume').right <= innerWidth;
            }), 'Listen and shared volume layout');
            assert.deepEqual(errors, []);
            const observed = await page.evaluate(() => window.observed);
            console.log(label, observed, 'late:', await page.locator('#late').textContent());
        }));
        if (usePlayer) {
            const desktop = pages[0].page;
            const iPhone = pages[2].page;
            await desktop.getByText('后台模式', { exact:true }).click();
            await desktop.waitForFunction(() => !!document.querySelector('#live-audio').srcObject &&
                !document.querySelector('#live-audio').paused && document.querySelector('#status').textContent === '正在收听');
            assert.equal(await iPhone.getByRole('radio', { name:'前台模式' }).isChecked(), true);
            const packetsBeforeSwitch = await desktop.evaluate(() => window.observed.packets);
            await desktop.getByText('前台模式', { exact:true }).click();
            await desktop.waitForFunction(count => !document.querySelector('#live-audio').srcObject &&
                window.observed.packets >= count + 20, packetsBeforeSwitch);
            await desktop.evaluate(() => {
                Object.defineProperty(document, 'hidden', { configurable:true, value:true });
                document.dispatchEvent(new Event('visibilitychange'));
            });
            assert.equal(await desktop.locator('#status').textContent(), '前台收听已暂停');
            await desktop.reload();
            assert.equal(await desktop.getByRole('radio', { name:'前台模式' }).isChecked(), true);
            await desktop.getByRole('button', { name:'开始收听' }).click();
            await desktop.getByRole('heading', { name:'Room Tone' }).waitFor();
            await iPhone.getByRole('heading', { name:'Room Tone' }).waitFor();
            await desktop.locator('#lyrics .current').waitFor();
            await desktop.waitForFunction(() => document.querySelector('#lyrics .current')?.textContent === 'A little closer now');
            await desktop.waitForFunction(() => document.querySelector('#lyrics').scrollTop > 70);
            await desktop.locator('#lyrics').dispatchEvent('wheel');
            await desktop.getByRole('button', { name:'继续跟随' }).click();
            assert.equal(await desktop.getByRole('button', { name:'继续跟随' }).isVisible(), false);
            await desktop.waitForFunction(() => document.querySelector('#artwork').naturalWidth > 0);
            for (const { page } of pages) {
                assert.ok(await page.locator('#artwork').evaluate(el => {
                    const rect = el.getBoundingClientRect();
                    return Math.abs(rect.width - rect.height) < 1;
                }));
            }
            const originalTint = await desktop.evaluate(() => document.documentElement.style.getPropertyValue('--tone'));
            assert.ok(originalTint);
            const newCover = await desktop.evaluate(() => {
                const canvas = document.createElement('canvas');
                const context = canvas.getContext('2d');
                context.fillStyle = '#bf4c1b';
                context.fillRect(0, 0, canvas.width, canvas.height);
                return canvas.toDataURL('image/png').split(',')[1];
            });
            await desktop.route('**/art/demo-1', route => route.fulfill({ contentType:'image/png', body:Buffer.from(newCover, 'base64') }));
            await desktop.locator('#next').click();
            for (const { page } of pages) await page.getByRole('heading', { name:'Afterglow' }).waitFor();
            await desktop.waitForFunction(previous => document.documentElement.style.getPropertyValue('--tone') !== previous, originalTint);
            await desktop.locator('#play').click();
            await iPhone.getByRole('button', { name:'播放', exact:true }).waitFor();
            await desktop.getByRole('button', { name:'Let the room go quiet' }).click();
            await iPhone.waitForFunction(() => +document.querySelector('#seek').value === 12);
            await desktop.waitForFunction(() => document.querySelector('.lyric.current')?.textContent === 'Let the room go quiet');
            assert.equal(await desktop.locator('.lyric.current .word.sung').count(), 1);
            await desktop.locator('#play').click();
            await desktop.waitForFunction(() => document.querySelectorAll('.lyric.current .word.sung').length >= 2);
            await desktop.locator('#play').click();
            await desktop.locator('#shuffle').click();
            await iPhone.waitForFunction(() => document.querySelector('#shuffle').getAttribute('aria-pressed') === 'true');
            await desktop.locator('#repeat').click();
            await iPhone.waitForFunction(() => document.querySelector('#repeat').dataset.repeat === 'all');
            await desktop.locator('#favorite').click();
            await iPhone.waitForFunction(() => document.querySelector('#favorite').getAttribute('aria-pressed') === 'true');
            const controlPage = await pages[0].browser.newPage();
            await controlPage.goto(receiver.href + '#control');
            await controlPage.getByText('Mac 控制端').waitFor();
            assert.equal(await controlPage.getByRole('button', { name:'开始收听' }).isVisible(), false);
            assert.equal(await controlPage.locator('#listen-modes').isVisible(), false);
            await iPhone.getByRole('button', { name:'全部静音' }).click();
            const masters = [...pages.map(({page}) => page), controlPage];
            for (const page of masters) await page.waitForFunction(() => document.querySelector('#volume-value').textContent === '0%');
            for (const {page} of pages) await page.evaluate(() => { window.observed.peak = 0; });
            await desktop.waitForTimeout(1100);
            for (const {page} of pages) assert.equal(await page.evaluate(() => window.observed.peak), 0);
            await controlPage.getByRole('button', { name:'恢复总音量' }).click();
            for (const page of masters) await page.waitForFunction(() => document.querySelector('#volume-value').textContent === '100%');
            for (const {page} of pages) await page.waitForFunction(() => window.observed.peak > 0.1);
            await controlPage.close();
            const headers = { Origin:receiver.origin, 'Content-Type':'application/json' };
            assert.equal((await fetch(new URL('command', receiver), { method:'POST', headers:{ ...headers, Origin:'http://example.test' }, body:'{"action":"next"}' })).status, 403);
            assert.equal((await fetch(new URL('command', receiver), { method:'POST', headers, body:'{"action":"seek","value":-1}' })).status, 400);
            assert.equal((await fetch(new URL('volume', receiver), { method:'POST', headers, body:'{"value":101}' })).status, 400);
            const original = await (await fetch(new URL('player', receiver))).json();
            const lyricsVariants = [
                [{ lyrics:'A plain text lyric', lyricsSource:'local' }, '纯文本', '#lyrics-source'],
                [{ lyrics:null, lyricsSource:null, onlineLyrics:false }, '在线歌词未开启', '#lyrics'],
                [{ lyrics:null, lyricsSource:null, onlineLyrics:true }, '未找到', '#lyrics'],
                [{ lyrics:null, lyricsSource:null, onlineLyrics:true, lyricsLookupFailed:true }, '在线歌词服务暂不可用', '#lyrics'],
            ];
            for (const [variant, expected, selector] of lyricsVariants) {
                await desktop.route('**/player', route => route.fulfill({ json:{ ...original, lyricsPending:false, ...variant } }));
                await desktop.waitForFunction(([sel, text]) => document.querySelector(sel).textContent.includes(text), [selector, expected]);
                await desktop.unroute('**/player');
            }
            const screenshots = process.env.LANCAST_SCREENSHOTS;
            if (screenshots) {
                await desktop.unroute('**/art/demo-1');
                await desktop.reload();
                await desktop.getByRole('heading', { name:'Afterglow' }).waitFor();
                await desktop.waitForFunction(() => document.querySelector('#artwork').complete && document.querySelector('#artwork').naturalWidth > 0);
                await desktop.screenshot({ path:resolve(screenshots, 'player-desktop.png'), fullPage:false });
                await iPhone.screenshot({ path:resolve(screenshots, 'player-iphone.png'), fullPage:false, scale:'css' });
                await desktop.getByRole('button', { name:'开始收听' }).click();
            }
            assert.ok(pages.every(({ errors }) => !errors.length));
            console.log('Player: four clients followed lyrics, changed artwork, and synchronized master volume and PCM.');
        }
        if (useSystem) {
            if (audio.exitCode === null) await once(audio, 'exit');
            await livePage.waitForTimeout(500);
            assert.ok(monitorSignal, 'Expected non-silent audio in the Mac output mixer');
            const capturedEnergy = (await liveEnergy(livePage)) - liveBaseline;
            assert.ok(capturedEnergy > 0.00005, 'The native stream did not decode Mac system audio: ' + capturedEnergy);
            await livePage.close();
            console.log('Mac system audio reached both the native Opus stream and the local mixer.');
            const page = pages[0].page;
            await page.waitForTimeout(850);
            const before = await page.evaluate(() => window.observed.marker);
            await page.waitForTimeout(500);
            assert.equal(await page.evaluate(() => window.observed.marker), before, 'System capture fed Mac output back into the stream');
        }
        await pages[0].page.getByRole('button', { name: '停止收听' }).click();
        assert.equal(await pages[0].page.locator('#status').textContent(), '已停止收听');
        host.kill();
        await Promise.all(pages.slice(1).map(({ page }) => page.getByText('广播已断开，请重新连接').waitFor()));
    } finally {
        if (audio?.exitCode === null) audio.kill();
        if (host.exitCode === null && host.signalCode === null) host.kill();
        if (scratch) rmSync(scratch, { recursive: true, force: true });
        await Promise.all(browsers.map(browser => browser.close()));
    }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
