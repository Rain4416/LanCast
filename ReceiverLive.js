'use strict';

const audioUI = id => document.getElementById(id);
const button = audioUI('listen');
const status = audioUI('status');
const adjust = audioUI('adjust');
const rtt = audioUI('rtt');
const late = audioUI('late');
const buffered = audioUI('buffered');
const syncDelta = audioUI('sync-delta');
const liveAudio = audioUI('live-audio');
const modes = audioUI('listen-modes');
const foreground = audioUI('foreground');
const controlOnly = location.hash === '#control';
const device = browserIdentity();
const userAgent = navigator.userAgent;
const label = /iPad/.test(userAgent) || (/Mac/.test(userAgent) && navigator.maxTouchPoints > 1) ? 'iPad' :
    /iPhone|iPod/.test(userAgent) ? 'iPhone' : /Android/.test(userAgent) ? 'Android' :
    /Windows/.test(userAgent) ? 'Windows' : /Mac/.test(userAgent) ? 'Mac' : '';
const foregroundCalibration = label === 'Windows' && /\bEdg\//.test(userAgent) && !!device;
audioUI('device-code').textContent = device ? device.slice(-6).toUpperCase() : '--';
let active;
let knownClockOffset = null;
const syncLead = 0.006;
const syncRecoveryLead = 0.032;
const syncReserveLimit = 0.120;
window.lancastAudio = {
    get clockOffset() { return knownClockOffset; },
    get outputCorrection() { return active?.kind === 'sync' ? foregroundCorrection(active) + (active.reserve ?? 0) * 1000 : 0; },
    get outputDelay() { return active?.kind === 'live' ? active.report?.delay ?? null : null; },
    updateMetadata
};
if (controlOnly) {
    button.hidden = true;
    modes.hidden = true;
    status.textContent = 'Mac 控制端';
    for (const id of ['adjust', 'adjust-label', 'adjust-readout', 'rtt', 'rtt-label', 'buffered', 'buffered-label',
        'sync-delta', 'sync-delta-label', 'device-code', 'device-code-label',
        'acoustic-state', 'acoustic-state-label']) audioUI(id).hidden = true;
} else {
    let saved;
    try { saved = localStorage.getItem('lancast-listen-mode'); } catch {}
    audioUI(saved === 'sync' ? 'foreground' : 'background').checked = true;
    updateModeDiagnostics();
}
try { adjust.value = localStorage.getItem('lancast-adjust') ?? '0'; } catch {}
const showAdjustment = () => { audioUI('value').textContent = adjust.value + ' ms'; };
showAdjustment();
adjust.addEventListener('input', showAdjustment);
adjust.addEventListener('change', () => {
    try { localStorage.setItem('lancast-adjust', adjust.value); } catch {}
    if (active?.kind === 'sync') {
        active.reserve = 0;
        resetSchedule(active);
    }
    if (active?.kind === 'live') sendTiming(active);
});

function browserIdentity() {
    try {
        const stored = localStorage.getItem('lancast-receiver-id');
        if (/^[0-9a-f]{32}$/.test(stored)) return stored;
    } catch {}
    if (!globalThis.crypto?.getRandomValues) return undefined;
    const created = Array.from(crypto.getRandomValues(new Uint8Array(16)), byte => byte.toString(16).padStart(2, '0')).join('');
    try { localStorage.setItem('lancast-receiver-id', created); } catch {}
    return created;
}

function resetSchedule(session) {
    for (const source of session.sources) source.stop();
    session.sources.clear();
    session.next = 0;
    session.packetEnd = undefined;
}

function foregroundCorrection(session) { return session.acousticCorrection ?? Number(adjust.value); }

function applyForegroundCorrection(session, message) {
    let command;
    try { command = JSON.parse(message); } catch { return; }
    const value = command?.correction;
    if (value !== null && (!Number.isFinite(value) || Math.abs(value) > 150)) return;
    session.alignmentRevision = command.revision;
    session.reportedUnstable = false;
    const previous = foregroundCorrection(session);
    session.acousticCorrection = value;
    if (foregroundCorrection(session) !== previous || (value !== null && session.reserve > 0)) {
        session.reserve = 0;
        resetSchedule(session);
    }
    adjust.disabled = value !== null;
    showForegroundAlignment(session);
}

function reportForegroundUnstable(session) {
    if (session.acousticCorrection == null || !session.alignmentRevision || session.reportedUnstable) return;
    const revision = session.alignmentRevision;
    session.reportedUnstable = true;
    jsonPost('foreground/unstable', revision, { signal:session.cancel.signal }).then(response => {
        if (!response.ok) throw Error('Stability report failed');
    }).catch(() => {
        if (session.alignmentRevision === revision) session.reportedUnstable = false;
    });
}

function showForegroundAlignment(session) {
    audioUI('acoustic-state').textContent = session.acousticCorrection == null ? '未实测' :
        session.reserve > 0 ? '正在防卡顿 · 同步可能有偏差' : '正在应用出声补偿';
}

async function measure(session, count) {
    const samples = [];
    for (let i = 0; i < count && active === session; i++) {
        const start = performance.now();
        const response = await fetch('clock', { cache:'no-store', signal:session.cancel.signal });
        if (!response.ok) throw Error('Clock unavailable');
        const remote = Number(await response.text());
        const end = performance.now();
        if (!Number.isFinite(remote)) throw Error('Invalid clock');
        samples.push({ rtt:end-start, offset:remote-(start+end)/2 });
    }
    if (active !== session || !samples.length) return;
    samples.sort((a,b) => a.rtt-b.rtt);
    const best = samples.slice(0, Math.min(3, samples.length)).sort((a,b) => a.offset-b.offset);
    session.offset = best[Math.floor(best.length/2)].offset;
    session.rtt = samples[0].rtt;
    session.offsetAt = performance.now();
    knownClockOffset = session.offset;
    rtt.textContent = samples[0].rtt.toFixed(1) + ' ms';
    if (session.kind === 'sync') buffered.textContent = session.next > 0 && session.audio.state === 'running'
        ? Math.max(0, Math.round((session.next - session.audio.currentTime) * 1000)) + ' ms' : '--';
}

function schedule(session, bytes) {
    if (active !== session || bytes.byteLength < 24 || (bytes.byteLength - 16) % 8) return;
    const view = new DataView(bytes);
    const rate = view.getFloat64(8, true);
    const senderTime = view.getFloat64(0, true);
    const deadline = senderTime - session.offset + foregroundCorrection(session);
    const audio = session.audio;
    if (!Number.isFinite(deadline) || !Number.isFinite(rate) || rate < 8000 || rate > 192000 || audio.state !== 'running') return;
    const stamp = audio.getOutputTimestamp?.();
    const now = performance.now();
    const current = audio.currentTime;
    const nominal = stamp?.performanceTime > 0 && Math.abs(now - stamp.performanceTime) < 500
        ? stamp.contextTime + (deadline - stamp.performanceTime) / 1000
        : current + (deadline - now) / 1000 - ((audio.outputLatency || 0) + (audio.baseLatency || 0));
    if (!Number.isFinite(nominal) || nominal > current + 2) return;
    const pcm = new Float32Array(bytes, 16);
    const frames = pcm.length / 2;
    const duration = frames / rate;
    const safe = current + syncLead;
    const next = session.next || 0;
    let reserve = session.reserve ?? 0;
    let time = nominal + reserve;
    const continuous = next >= safe && Math.abs(senderTime - session.packetEnd) <= 2;
    const earliest = Math.max(safe, next);
    if (!continuous && next < safe && time + duration - 1 / rate < earliest &&
        nominal + syncReserveLimit + duration - 1 / rate >= earliest) {
        // Rebuffer only after the queue runs dry. Don't interrupt audio already scheduled.
        reserve = Math.min(syncReserveLimit, earliest - nominal + syncRecoveryLead);
        time = nominal + reserve;
    }
    const skipped = continuous ? 0 : Math.max(0, Math.ceil((earliest - time) * rate));
    if (skipped >= frames) {
        late.textContent = String(++session.late);
        reportForegroundUnstable(session);
        return;
    }
    const buffer = audio.createBuffer(2, frames, rate);
    const left = buffer.getChannelData(0), right = buffer.getChannelData(1);
    for (let i = skipped; i < frames; i++) {
        left[i] = pcm[i * 2];
        right[i] = pcm[i * 2 + 1];
    }
    if (skipped || (next > 0 && !continuous)) {
        const fade = Math.min(frames - skipped, Math.round(rate * 0.002));
        for (let i = 0; i < fade; i++) {
            left[skipped + i] *= i / fade;
            right[skipped + i] *= i / fade;
        }
    }
    const offset = skipped / rate;
    const start = continuous ? next : Math.max(earliest, time + offset);
    const speed = continuous ? 1 + Math.max(-0.005, Math.min(0.005, (start - time) * 2)) : 1;
    const source = audio.createBufferSource();
    source.buffer = buffer;
    source.playbackRate.value = speed;
    source.connect(audio.destination);
    session.sources.add(source);
    source.onended = () => session.sources.delete(source);
    source.start(start, offset);
    session.next = start + (duration - offset) / speed;
    session.packetEnd = senderTime + duration * 1000;
    if (reserve !== session.reserve) {
        session.reserve = reserve;
        if (foregroundCalibration) showForegroundAlignment(session);
    }
    if (reserve > 0 || skipped > 0 || (next > 0 && start - next > 0.003)) reportForegroundUnstable(session);
    if (++session.played === 1) status.textContent = '正在收听';
}

function retrySync(session) {
    if (active !== session) return;
    if (session.retry >= 5) { disconnect('广播已断开，请重新连接'); return; }
    resetSchedule(session);
    session.played = 0;
    status.textContent = '正在重新连接';
    const wait = Math.min(350 * 2 ** session.retry++, 2500);
    session.retryTimer = setTimeout(() => connectSync(session), wait);
}

async function connectSync(session) {
    try {
        await measure(session, 9);
        if (active !== session) return;
        const socketURL = new URL('stream', location.href);
        if (foregroundCalibration) socketURL.searchParams.set('foreground', device);
        socketURL.protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
        const socket = new WebSocket(socketURL);
        session.socket = socket;
        session.lastPacket = performance.now();
        socket.binaryType = 'arraybuffer';
        socket.onopen = () => { if (active === session) status.textContent = '已连接，等待广播'; };
        socket.onmessage = event => {
            if (active !== session || session.socket !== socket) return;
            if (typeof event.data === 'string') { applyForegroundCorrection(session, event.data); return; }
            session.lastPacket = performance.now();
            session.retry = 0;
            schedule(session, event.data);
        };
        socket.onclose = () => { if (active === session && session.socket === socket) retrySync(session); };
    } catch { retrySync(session); }
}

function showConnectedState(session) {
    if (active !== session || !session.started || liveAudio.paused) return;
    const report = session.report;
    status.textContent = !report?.ready ? '正在准备播放' : '正在收听';
    button.textContent = '停止收听';
    button.setAttribute('data-listening', '');
}

function markNativePlaying(session) {
    if (active !== session || !session.receiver || !liveAudio.srcObject || liveAudio.paused) return;
    session.started = true;
    clearTimeout(session.startup);
    mediaActions(true);
    updateMetadata();
    showConnectedState(session);
}

function jsonPost(path, payload, options = {}) {
    return fetch(path, { method:'POST', headers:{ 'Content-Type':'application/json' }, body:JSON.stringify(payload), ...options });
}

function disconnect(message) {
    const session = active;
    active = null;
    if (session) {
        session.cancel.abort();
        clearInterval(session.timer);
        clearTimeout(session.startup);
        clearTimeout(session.retryTimer);
        clearTimeout(session.failureTimer);
        session.socket?.close();
        if (session.kind === 'sync') {
            resetSchedule(session);
            session.audio.close().catch(() => {});
        }
        else {
            session.pc?.close();
            if (session.id) jsonPost('live/leave', { id:session.id }, { keepalive:true }).catch(() => {});
            liveAudio.pause();
            liveAudio.srcObject = null;
            liveAudio.removeAttribute('src');
            liveAudio.loop = false;
            if (session.armURL) URL.revokeObjectURL(session.armURL);
            liveAudio.load();
            mediaActions(false);
        }
    }
    adjust.disabled = false;
    audioUI('acoustic-state').textContent = '未收听';
    button.textContent = '开始收听';
    button.removeAttribute('data-listening');
    status.textContent = message;
}

let playingMetadata = {};
function updateMetadata(metadata) {
    if (metadata) playingMetadata = metadata;
    if (!active?.started || !navigator.mediaSession || typeof MediaMetadata === 'undefined') return;
    const { title = 'LanCast', artist = 'Mac 直播音频', album = '', artwork = 'cover.png' } = playingMetadata;
    const key = JSON.stringify([title, artist, album, artwork]);
    if (key === active.metadataKey) return;
    active.metadataKey = key;
    navigator.mediaSession.metadata = new MediaMetadata({ title, artist, album,
        artwork:[{ src:new URL(artwork, location.href).href }] });
}

function mediaActions(enabled) {
    const media = navigator.mediaSession;
    if (!media) return;
    if (!enabled) media.metadata = null;
    media.playbackState = enabled ? liveAudio.paused ? 'paused' : 'playing' : 'none';
    const actions = { play:() => playLive(active), pause:() => liveAudio.pause(), stop:() => disconnect('已停止收听') };
    for (const [action, handler] of Object.entries(actions)) {
        try { media.setActionHandler(action, enabled ? handler : null); } catch {}
    }
}

function playLive(session) {
    if (active !== session || !session?.receiver) return;
    liveAudio.play().then(() => markNativePlaying(session)).catch(() => {
        if (active === session && liveAudio.paused) showInterrupted(session);
    });
}

function showInterrupted(session) {
    if (active !== session || !session.receiver) return;
    status.textContent = '收听已暂停';
    button.textContent = '继续收听';
    button.removeAttribute('data-listening');
    if (session.started) mediaActions(true);
}

function armNativeAudio() {
    // Safari attaches autoplay permission to the media element used inside the click.
    const wav = new Uint8Array(44 + 1600);
    const h = new DataView(wav.buffer);
    for (const [offset, tag] of [[0, 'RIFF'], [8, 'WAVEfmt '], [36, 'data']]) wav.set(new TextEncoder().encode(tag), offset);
    for (const [offset, n] of [[4, wav.length - 8], [16, 16], [24, 8000], [28, 16000], [40, 1600]]) h.setUint32(offset, n, true);
    for (const [offset, n] of [[20, 1], [22, 1], [32, 2], [34, 16]]) h.setUint16(offset, n, true);
    const url = URL.createObjectURL(new Blob([wav], { type:'audio/wav' }));
    liveAudio.src = url;
    liveAudio.loop = true;
    liveAudio.play().catch(() => {});
    return url;
}

function sourcePath(session) {
    const now = performance.now();
    if (!Number.isFinite(session.offset) || session.rtt > 100 || now - session.offsetAt > 20000) return null;
    const source = session.receiver.getSynchronizationSources?.()[0];
    if (!Number.isFinite(source?.rtpTimestamp) || !Number.isFinite(source.timestamp) || session.lastRTP === source.rtpTimestamp) return null;
    const playedAt = source.timestamp > 1e12 ? source.timestamp - performance.timeOrigin : source.timestamp;
    if (playedAt < now - 400 || playedAt > now + 40) return null;
    const period = 2 ** 32 / 48;
    const raw = (source.rtpTimestamp >>> 0) / 48;
    const sentAt = raw + Math.round((now + session.offset - raw) / period) * period;
    const path = playedAt + session.offset - sentAt;
    if (path < -7 || path > 900) return null;
    session.lastRTP = source.rtpTimestamp;
    return Math.max(0, path);
}

function jitterPath(session, entry, now) {
    if (!entry || !Number.isFinite(entry.jitterBufferDelay) || entry.jitterBufferDelay < 0) return null;
    const previous = session.jitter;
    const age = now - previous?.at;
    if (entry.id === previous?.id && age < 200) return null;
    session.jitter = { id:entry.id, count:entry.jitterBufferEmittedCount, delay:entry.jitterBufferDelay, at:now };
    if (!previous || previous.id !== entry.id || age > 12000) return null;
    // The lifetime average hides changes that start well into the session.
    const count = entry.jitterBufferEmittedCount - previous.count;
    const delay = entry.jitterBufferDelay - previous.delay;
    if (count <= 0 || delay < 0) return null;
    const path = delay * 1000 / count + (session.rtt ?? 0) / 2 + 20;
    return Number.isFinite(path) && path <= 900 ? Math.max(15, path) : null;
}

function outputPath(session, entry, now) {
    if (entry?.type !== 'media-playout' || entry.kind !== 'audio' ||
        !Number.isFinite(entry.totalPlayoutDelay) || entry.totalPlayoutDelay < 0 ||
        !Number.isFinite(entry.totalSamplesCount) || entry.totalSamplesCount <= 0) return null;
    const previous = session.playout;
    const age = now - previous?.at;
    if (previous?.id === entry.id && age < 200) return null;
    session.playout = { id:entry.id, count:entry.totalSamplesCount, delay:entry.totalPlayoutDelay, at:now };
    if (previous?.id !== entry.id || age > 12000) return null;
    const count = entry.totalSamplesCount - previous.count;
    const delay = entry.totalPlayoutDelay - previous.delay;
    if (count <= 0 || delay < 0) return null;
    const path = delay * 1000 / count;
    return path <= 500 ? path : null;
}

async function sendTiming(session, refreshClock = false) {
    if (active !== session || !session.id || !session.receiver || session.reporting || liveAudio.paused) return;
    session.reporting = true;
    session.timingCheck = performance.now();
    try {
        if (refreshClock || session.clockCheck == null || session.timingCheck - session.clockCheck >= 10000) {
            session.clockCheck = session.timingCheck;
            try { await measure(session, session.offset == null ? 7 : 4); } catch {}
        }
        if (active !== session || liveAudio.paused) return;
        let path = sourcePath(session);
        let kind = path === null ? 0 : 2;
        let output = null;
        try {
            const reports = await session.receiver.getStats();
            const entry = [...reports.values()].find(s => s.type === 'inbound-rtp' && s.jitterBufferEmittedCount > 0);
            const now = performance.now();
            // Keep the fallback counters warm while RTP timestamps are available.
            const jitter = jitterPath(session, entry, now);
            if (path === null && jitter !== null) { path = jitter; kind = 1; }
            output = outputPath(session, reports.get(entry?.playoutId), now);
        } catch {}
        if (active !== session || liveAudio.paused) return;
        const response = await jsonPost('live/timing', { id:session.id, path, kind, output, correction:Number(adjust.value) },
            { signal:session.cancel.signal });
        if (response.status === 404 && active === session) { disconnect('广播已断开，请重新连接'); return; }
        if (!response.ok) return;
        const report = await response.json();
        if (active !== session) return;
        session.report = report;
        buffered.textContent = report.ready ? Math.round(report.delay) + ' ms' : '--';
        adjust.disabled = report.acoustic;
        audioUI('acoustic-state').textContent = report.acoustic ? '正在应用出声补偿' : '未实测';
        syncDelta.textContent = report.acoustic ? (report.measured ? '实测基准 · 持续校时' : '保持实测补偿') :
            report.measured ? (report.delta > 0 ? '+' : '') + report.delta + ' ms' : '暂无新估算';
        showConnectedState(session);
    } catch {} finally { session.reporting = false; }
}

async function openLive(session) {
    try {
        const pc = new RTCPeerConnection({ iceServers:[], bundlePolicy:'max-bundle' });
        session.pc = pc;
        const transceiver = pc.addTransceiver('audio', { direction:'recvonly' });
        // A native buffer target stays in effect even if the page stops running timers.
        if ('jitterBufferTarget' in transceiver.receiver) {
            try { transceiver.receiver.jitterBufferTarget = 70; } catch {}
        }
        const opus = RTCRtpReceiver.getCapabilities?.('audio')?.codecs?.filter(c => c.mimeType.toLowerCase() === 'audio/opus');
        if (opus?.length && transceiver.setCodecPreferences) {
            try { transceiver.setCodecPreferences(opus); } catch {}
        }
        const options = { signal:session.cancel.signal };
        pc.addEventListener('track', event => {
            if (active !== session) return;
            session.receiver = event.receiver;
            liveAudio.loop = false;
            liveAudio.removeAttribute('src');
            liveAudio.srcObject = event.streams[0] || new MediaStream([event.track]);
            URL.revokeObjectURL(session.armURL);
            session.armURL = null;
            playLive(session);
            event.track.addEventListener('ended', () => {
                if (active === session) disconnect('广播已断开，请重新连接');
            }, options);
        }, options);
        const checkConnection = () => {
            if (active !== session) return;
            clearTimeout(session.failureTimer);
            const state = pc.connectionState || pc.iceConnectionState;
            if (state === 'disconnected') {
                status.textContent = '正在恢复连接';
                session.failureTimer = setTimeout(() => {
                    if (active === session) disconnect('广播已断开，请重新连接');
                }, 7000);
            } else if (state === 'failed' || state === 'closed') disconnect('广播已断开，请重新连接');
            else if (state === 'connected') showConnectedState(session);
        };
        pc.addEventListener('connectionstatechange', checkConnection, options);
        pc.addEventListener('iceconnectionstatechange', checkConnection, options);
        const offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        if (active !== session) return;
        const response = await jsonPost('live/offer', { sdp:offer.sdp, device, label }, options);
        if (!response.ok) throw Error('Live offer rejected: ' + response.status);
        const answer = await response.json();
        if (active !== session) return;
        session.id = answer.id;
        await pc.setRemoteDescription({ type:'answer', sdp:answer.sdp });
        if (active !== session) return;
        sendTiming(session);
        session.timer = setInterval(() => {
            if (document.hidden && session.report?.ready && performance.now() - session.timingCheck < 1200) return;
            sendTiming(session);
        }, 300);
    } catch {
        if (active === session) disconnect('连接失败，请检查 Mac 的广播和网络');
    }
}

function startLive() {
    if (!window.RTCPeerConnection) { disconnect('此浏览器不支持默认收听'); return; }
    const session = { kind:'live', cancel:new AbortController() };
    active = session;
    try { if (navigator.audioSession) navigator.audioSession.type = 'playback'; } catch {}
    const options = { signal:session.cancel.signal };
    liveAudio.addEventListener('playing', () => markNativePlaying(session), options);
    liveAudio.addEventListener('play', () => { if (session.started) markNativePlaying(session); }, options);
    liveAudio.addEventListener('pause', () => { if (session.started && liveAudio.paused) showInterrupted(session); }, options);
    liveAudio.addEventListener('error', () => { if (session.started) disconnect('音频已中断，请重新连接'); }, options);
    session.armURL = armNativeAudio();
    session.startup = setTimeout(() => {
        if (active !== session || session.started) return;
        if (session.pc?.connectionState === 'connected' && liveAudio.paused) showInterrupted(session);
        else disconnect('未收到低延迟音频，请检查局域网连接');
    }, 10000);
    openLive(session);
}

function updateModeDiagnostics() {
    const sync = foreground.checked;
    audioUI('buffered-label').textContent = sync ? '预计播放余量' : '预计播放延迟';
    for (const id of ['late', 'late-label']) audioUI(id).hidden = !sync;
    for (const id of ['sync-delta', 'sync-delta-label']) audioUI(id).hidden = sync;
    for (const id of ['acoustic-state', 'acoustic-state-label']) audioUI(id).hidden = sync && !foregroundCalibration;
}

async function startListening() {
    if (foreground.checked && document.hidden) return;
    if (navigator.mediaSession) navigator.mediaSession.playbackState = 'none';
    status.textContent = '正在连接';
    button.textContent = '停止收听';
    button.setAttribute('data-listening', '');
    late.textContent = '0';
    rtt.textContent = buffered.textContent = syncDelta.textContent = '--';
    if (!foreground.checked) { startLive(); return; }
    const Audio = window.AudioContext || window.webkitAudioContext;
    if (!Audio) { disconnect('此浏览器不支持音频播放'); return; }
    let session;
    try {
        session = { kind:'sync', audio:new Audio(), cancel:new AbortController(), late:0, played:0, retry:0, sources:new Set() };
        active = session;
        await session.audio.resume();
        if (active !== session) return;
        connectSync(session);
        session.timer = setInterval(() => {
            if (session.socket?.readyState === WebSocket.OPEN) {
                if (performance.now() - session.lastPacket > 6000) session.socket.close();
                else measure(session, 4).catch(() => {});
            }
        }, 4500);
    } catch {
        if (!session || active === session) disconnect('连接失败，请检查 Mac 的广播和网络');
    }
}

button.addEventListener('click', () => {
    if (controlOnly) return;
    if (active?.kind === 'live' && button.textContent === '继续收听') { playLive(active); return; }
    if (active) { disconnect('已停止收听'); return; }
    startListening();
});

modes.addEventListener('change', () => {
    if (controlOnly) return;
    try { localStorage.setItem('lancast-listen-mode', foreground.checked ? 'sync' : 'live'); } catch {}
    updateModeDiagnostics();
    if (active) {
        disconnect('正在切换收听模式');
        startListening();
    }
});

window.addEventListener('pagehide', event => { if (active && !event.persisted) disconnect('已停止收听'); });
document.addEventListener('visibilitychange', () => {
    const session = active;
    if (!session) return;
    if (session.kind === 'sync') {
        if (document.hidden) disconnect('前台收听已暂停');
    } else if (!document.hidden) {
        if (liveAudio.paused && session.started) showInterrupted(session);
        else if (session.started) markNativePlaying(session);
        sendTiming(session, true);
    }
});
