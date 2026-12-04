const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { networkInterfaces } = require('node:os');
const { resolve } = require('node:path');
const { createInterface } = require('node:readline');
const { setTimeout: sleep } = require('node:timers/promises');
const { chromium, webkit, devices } = require(process.env.LANCAST_PLAYWRIGHT || 'playwright');

async function sample(page) {
    return page.evaluate(async () => {
        const pc = window.connection;
        const audio = document.querySelector('#live-audio');
        const receiver = pc?.getReceivers()[0];
        const rtp = receiver && [...(await window.nativeStats(receiver)).values()].find(report => report.type === 'inbound-rtp');
        return { state:pc?.connectionState, active:Boolean(audio.srcObject), paused:audio.paused, time:audio.currentTime,
            packets:rtp?.packetsReceived, samples:rtp?.jitterBufferEmittedCount, energy:rtp?.totalAudioEnergy,
            clocks:window.clockReports, timing:window.timingReport, lastTiming:window.timingLastRequest,
            bufferTarget:receiver && ('jitterBufferTarget' in receiver ? receiver.jitterBufferTarget : 'unsupported'),
            status:document.querySelector('#status').textContent };
    });
}

async function waitFor(page, predicate, name, timeout = 13000) {
    const end = Date.now() + timeout;
    let current;
    while (Date.now() < end) {
        current = await sample(page);
        if (predicate(current)) return current;
        await sleep(150);
    }
    assert.fail(name + ': ' + JSON.stringify(current));
}

async function run() {
    const host = spawn(resolve(process.argv[2]), ['--self-test', '--demo-player'], { stdio:['ignore', 'pipe', 'inherit'] });
    const lines = createInterface({ input:host.stdout });
    const exit = once(host, 'exit');
    const browsers = [];
    try {
        const [url] = await Promise.race([once(lines, 'line'), exit.then(() => { throw Error('Host exited'); }),
            sleep(15000, null, { ref:false }).then(() => { throw Error('Host startup timed out'); })]);
        const receiver = new URL(url);
        const address = Object.entries(networkInterfaces()).filter(([name]) => name.startsWith('en'))
            .flatMap(([, interfaces]) => interfaces).find(iface => iface.family === 'IPv4' && !iface.internal);
        if (address && !process.argv.includes('--loopback')) receiver.hostname = address.address;
        console.log('Network path:', receiver.hostname === '127.0.0.1' ? 'loopback' : 'Mac LAN IPv4');
        const configs = [
            ['Chromium desktop', chromium, { viewport:{ width:1366, height:768 } }],
            ['Chromium Android profile', chromium, devices['Pixel 7']],
            ['WebKit iPhone profile', webkit, devices['iPhone 15']],
            ['WebKit iPad profile', webkit, devices['iPad Pro 11']],
        ];
        const selected = process.env.LANCAST_RTC_LABEL ? configs.filter(([label]) => label.includes(process.env.LANCAST_RTC_LABEL)) : configs;
        const pages = await Promise.all(selected.map(async ([label, engine, options]) => {
            const browser = await engine.launch();
            browsers.push(browser);
            const page = await browser.newPage(options);
            const errors = [];
            page.on('pageerror', error => errors.push(error));
            if (process.env.LANCAST_RTC_LABEL) {
                page.on('console', message => console.log(label, message.text()));
                await page.addInitScript(() => document.addEventListener('DOMContentLoaded', () => {
                    const log = () => console.log(JSON.stringify({ state:window.connection?.connectionState,
                        ice:window.connection?.iceConnectionState, gathering:window.connection?.iceGatheringState,
                        sdp:window.connection?.localDescription?.sdp?.split('\r\n').filter(line => line.startsWith('a=candidate:')) }));
                    setInterval(log, 1000);
                }));
            }
            page.on('response', response => {
                if (response.url().includes('/live/') && !response.ok()) console.error(label, 'HTTP', response.status(), new URL(response.url()).pathname.split('/').at(-1));
            });
            await page.addInitScript(useFixture => {
                window.clockReports = 0;
                window.RTCPeerConnection = class extends RTCPeerConnection {
                    constructor(...args) { super(...args); window.connection = this; }
                };
                const stats = RTCRtpReceiver.prototype.getStats;
                window.nativeStats = receiver => stats.call(receiver);
                if (useFixture) {
                    // Simulate a well-established receiver whose jitter buffer grows in the background.
                    window.fixture = { buffer:55, delay:55 * 48_000, output:20, playout:20 * 48_000, count:48_000_000 };
                    RTCRtpReceiver.prototype.getSynchronizationSources = () => [];
                    RTCRtpReceiver.prototype.getStats = async function() {
                        const fixture = window.fixture;
                        fixture.count += 48_000;
                        fixture.delay += fixture.buffer * 48;
                        fixture.playout += fixture.output * 48;
                        return new Map([['fixture', { id:'fixture', type:'inbound-rtp', playoutId:'output',
                            jitterBufferEmittedCount:fixture.count, jitterBufferDelay:fixture.delay }],
                        ['output', { id:'output', type:'media-playout', kind:'audio',
                            totalSamplesCount:fixture.count, totalPlayoutDelay:fixture.playout }]]);
                    };
                }
                const original = window.fetch;
                window.fetch = async (path, options) => {
                    if (path === 'clock' || path === 'live/timing') {
                        if (window.suspendTiming) throw Error('Simulated background timer suspension');
                        window.clockReports++;
                    }
                    const response = await original(path, options);
                    if (path === 'live/timing' && response.ok) {
                        window.timingReport = await response.clone().json();
                        window.timingLastRequest = JSON.parse(options.body);
                    }
                    return response;
                };
            }, label === 'WebKit iPhone profile');
            await page.goto(receiver.href);
            assert.equal(await page.getByRole('radio', { name:'后台模式' }).isChecked(), true);
            await page.getByRole('button', { name:'开始收听', exact:true }).click();
            const start = await waitFor(page, s => s.active && !s.paused && s.packets > 220 && s.timing?.ready && s.energy > 0.0001 &&
                (!s.timing.measured || Math.abs(s.timing.delta) <= 20), label);
            assert.equal(start.timing.target, 250);
            if (start.bufferTarget !== 'unsupported') assert.equal(start.bufferTarget, 70);
            assert.ok(await page.evaluate(() => document.body.scrollWidth <= innerWidth));
            await page.getByRole('heading', { name:'Room Tone', exact:true }).waitFor();
            assert.ok(await page.evaluate(() => !navigator.mediaSession || navigator.mediaSession.metadata?.title === 'Room Tone'));
            console.log(label, 'native audio with', start.timing.measured ? 'estimated offset ' + start.timing.delta + ' ms' : 'no playout measurement');
            return { label, page, errors };
        }));
        if (selected.length < configs.length) return;
        const phone = pages[2].page;
        await phone.locator('#live-audio').evaluate(el => el.pause());
        await phone.getByRole('button', { name:'继续收听', exact:true }).click();
        await waitFor(phone, s => s.active && !s.paused, 'native play resumed');
        await phone.getByRole('button', { name:'停止收听', exact:true }).waitFor({ timeout:6000 });
        const handsets = pages.slice(1);
        const hidden = await Promise.all(handsets.map(async ({page}) => {
            await page.evaluate(() => {
                Object.defineProperty(document, 'hidden', { configurable:true, value:true });
                document.dispatchEvent(new Event('visibilitychange'));
                dispatchEvent(new PageTransitionEvent('pagehide', { persisted:true }));
            });
            await sleep(400);
            return sample(page);
        }));
        const initial = await waitFor(phone, s => s.lastTiming?.kind === 1 && s.lastTiming?.output === 20 &&
            s.timing?.measured && Math.abs(s.timing.delta) <= 10,
            'phone settled on the common timeline');
        const initialHold = initial.timing.delay - initial.lastTiming.path;
        await phone.evaluate(() => { window.fixture.buffer += 60; });
        const corrected = await waitFor(phone, s => s.lastTiming?.path >= initial.lastTiming.path + 58 && s.timing?.measured &&
            Math.abs(s.timing.delta) <= 10 && Math.abs(initialHold - (s.timing.delay - s.lastTiming.path) - 60) <= 10,
            'hidden phone did not follow the increase in buffer delay');
        console.log('Simulated late drift of 60 ms: the host reduced hold by',
            Math.round(initialHold - (corrected.timing.delay - corrected.lastTiming.path)), 'ms without leaving the native stream.');
        const holdBeforeOutputChange = corrected.timing.delay - corrected.lastTiming.path;
        await phone.evaluate(() => { window.fixture.output += 40; });
        const outputCorrected = await waitFor(phone, s => s.lastTiming?.output === 60 && s.timing?.measured &&
            Math.abs(s.timing.delta) <= 8 &&
            Math.abs(holdBeforeOutputChange - (s.timing.delay - s.lastTiming.path - 40) - 40) <= 10,
            'hidden phone did not correct the playback output delay');
        const outputHold = outputCorrected.timing.delay - outputCorrected.lastTiming.path - 40;
        assert.ok(Math.abs(holdBeforeOutputChange - outputHold - 40) <= 10);
        console.log('Simulated output-only drift of 40 ms: the host adjusted hold by',
            Math.round(holdBeforeOutputChange - outputHold), 'ms without leaving the native stream.');
        const hiddenMS = Number(process.env.LANCAST_HIDDEN_MS || 6000);
        await sleep(hiddenMS);
        await Promise.all(handsets.map(async ({label, page}, index) => {
            const initial = hidden[index];
            const later = await sample(page);
            assert.ok(later.samples - initial.samples >= hiddenMS * 42 && later.energy > initial.energy,
                label + ' stopped decoding in the simulated background');
            assert.ok(later.clocks > initial.clocks, label + ' did not report timing in the simulated background');
            assert.equal(later.paused, false);
            console.log(label, 'native audio continued decoding while hidden for at least', hiddenMS / 1000, 'seconds');
        }));
        await phone.evaluate(() => { window.suspendTiming = true; });
        await sleep(500);
        const frozen = await sample(phone);
        await sleep(3000);
        const afterFreeze = await sample(phone);
        assert.equal(afterFreeze.clocks, frozen.clocks);
        assert.deepEqual(afterFreeze.timing, frozen.timing);
        assert.ok(afterFreeze.samples - frozen.samples >= 120_000 && !afterFreeze.paused,
            'native playback depended on reporting from the page');
        console.log('Simulated suspension of timing reports did not interrupt native playback.');
        await phone.evaluate(() => { window.suspendTiming = false; });
        await pages[0].page.getByRole('button', { name:'全部静音', exact:true }).click();
        await sleep(1500);
        const muted = await Promise.all(pages.map(({page}) => sample(page)));
        await sleep(1300);
        for (const [index, {page, label}] of pages.entries()) {
            const now = await sample(page);
            assert.ok(now.packets > muted[index].packets + 50, label + ' muted stream stopped');
            assert.ok(now.energy - muted[index].energy < 0.00001, label + ' volume did not mute audio: ' + (now.energy - muted[index].energy));
        }
        await pages[0].page.getByRole('button', { name:'恢复总音量', exact:true }).click();
        await Promise.all(handsets.map(({page}, index) => waitFor(page, s => s.energy > muted[index + 1].energy + 0.0001, 'unmuted while hidden')));
        await phone.evaluate(() => {
            delete document.hidden;
            document.dispatchEvent(new Event('visibilitychange'));
        });
        await phone.getByRole('button', { name:'停止收听', exact:true }).click({ timeout:6000 });
        assert.equal(await phone.locator('#live-audio').evaluate(el => el.paused && el.srcObject === null), true);
        assert.ok(pages.every(({ errors }) => !errors.length), pages.flatMap(({ errors }) => errors).join('\n'));
        const screenshots = process.env.LANCAST_SCREENSHOTS;
        if (screenshots) await phone.screenshot({ path:resolve(screenshots, 'live-iphone.png'), scale:'css' });
        await pages[0].page.getByRole('button', { name:'停止收听', exact:true }).click();
        assert.equal(await pages[0].page.locator('#status').textContent(), '已停止收听');
        host.kill();
        await phone.getByRole('button', { name:'开始收听', exact:true }).click();
        await phone.getByText('连接失败，请检查 Mac 的广播和网络').waitFor({ timeout:15000 });
        console.log('No physical lock screen or speaker timing measurement was performed.');
    } finally {
        if (host.exitCode === null && host.signalCode === null) host.kill();
        await Promise.all(browsers.map(browser => browser.close()));
        await exit;
    }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
