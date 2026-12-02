const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { resolve } = require('node:path');
const { createInterface } = require('node:readline');
const { setTimeout: sleep } = require('node:timers/promises');
const { chromium } = require(process.env.LANCAST_PLAYWRIGHT || 'playwright');

async function run() {
    const host = spawn(resolve(process.argv[2]), [], { stdio:['pipe', 'pipe', 'inherit'] });
    const lines = createInterface({ input:host.stdout });
    const exit = once(host, 'exit');
    const readLine = () => Promise.race([once(lines, 'line').then(([line]) => line),
        exit.then(([code]) => { throw Error('Probe relay exited: ' + code); }),
        sleep(16000, null, { ref:false }).then(() => { throw Error('Probe relay did not respond'); })]);
    let browser;
    try {
        const url = await readLine();
        browser = await chromium.launch({ args:['--mute-audio', '--autoplay-policy=no-user-gesture-required'] });
        const ids = ['a'.repeat(32), 'b'.repeat(32)];
        const [target, other] = await Promise.all(ids.map(async id => {
            const page = await browser.newPage();
            await page.addInitScript(device => {
                localStorage.setItem('lancast-receiver-id', device);
                const fetchFromHost = window.fetch;
                window.fetch = async (path, ...options) => {
                    const response = await fetchFromHost(path, ...options);
                    if (path === 'live/timing' && response.ok) window.relayTiming = await response.clone().json();
                    return response;
                };
            }, id);
            await page.goto(url);
            assert.equal(await page.locator('#device-code').textContent(), id.slice(-6).toUpperCase());
            await page.getByRole('button', { name:'开始收听', exact:true }).click();
            await page.waitForFunction(() => window.relayTiming?.ready);
            await page.evaluate(async () => {
                const context = new AudioContext();
                await context.resume();
                const source = context.createMediaStreamSource(document.querySelector('#live-audio').srcObject);
                const analyser = context.createAnalyser();
                analyser.fftSize = 2048;
                analyser.smoothingTimeConstant = 0;
                source.connect(analyser);
                const gain = context.createGain();
                gain.gain.value = 0;
                analyser.connect(gain);
                gain.connect(context.destination);
                const bins = new Float32Array(analyser.frequencyBinCount);
                const index = hz => Math.round(hz / context.sampleRate * analyser.fftSize);
                window.probeHits = [0, 0];
                setInterval(() => {
                    analyser.getFloatFrequencyData(bins);
                    [1810, 2330].forEach((hz, i) => {
                        const peak = index(hz);
                        if (bins[peak] > -47 && bins[peak] > bins[index(hz - 162)] + 9 &&
                            bins[peak] > bins[index(hz + 162)] + 9) window.probeHits[i]++;
                    });
                }, 8);
            });
            return page;
        }));
        await target.evaluate(() => { Object.defineProperty(document, 'hidden', { configurable:true, value:true }); });
        let next = readLine();
        host.stdin.write(ids[0] + '\n');
        assert.equal(await next, 'probe-started');
        next = readLine();
        assert.equal(await next, 'aligned');
        const targetHits = await target.evaluate(() => window.probeHits);
        const otherHits = await other.evaluate(() => window.probeHits);
        assert.ok(targetHits.every(hits => hits > 3), 'selected browser did not decode the probe: ' + targetHits);
        assert.deepEqual(otherHits, [0, 0]);
        await other.waitForFunction(() => window.relayTiming?.target === 360 && !window.relayTiming.acoustic);
        await target.reload();
        await target.getByRole('button', { name:'开始收听', exact:true }).click();
        await target.waitForFunction(() => window.relayTiming?.ready && window.relayTiming.acoustic && window.relayTiming.target === 360);
        assert.ok(await target.locator('#adjust').isDisabled());
        console.log('Only the selected hidden browser decoded the markers; reconnect reapplied the stored route and shared target.');
    } finally {
        if (host.exitCode === null && host.signalCode === null) host.kill();
        await browser?.close();
        await exit;
    }
}

run().catch(error => { console.error(error); process.exitCode = 1; });
