'use strict';

const $ = id => document.getElementById(id);
const icons = {
    play:'<path d="M8 5v14l11-7z" fill="currentColor"/>',
    pause:'<path d="M9 5H6v14h3zM18 5h-3v14h3z" fill="currentColor"/>',
    previous:'<path d="M5 5v14m14-14L8 12l11 7z"/>',
    next:'<path d="M19 5v14M5 5l11 7-11 7z"/>',
    shuffle:'<path d="M2 5h2.5c5 0 6 14 12 14H22m-4-4 4 4-4 4M2 19h2.5c2.5 0 4-4 5-6m4-4c1-2 2-4 4-4H22m-4-4 4 4-4 4"/>',
    repeat:'<path d="m17 2 4 4-4 4M3 11V9a3 3 0 0 1 3-3h15M7 22l-4-4 4-4m14-1v2a3 3 0 0 1-3 3H3"/>',
    heart:'<path d="M20.8 4.6a5.5 5.5 0 0 0-7.8 0l-1 1-1-1a5.5 5.5 0 0 0-7.8 7.8l1 1 7.8 7.6 7.8-7.6 1-1a5.5 5.5 0 0 0 0-7.8Z"/>',
    volume:'<path d="M11 5 6 9H3v6h3l5 4zM15 9a4 4 0 0 1 0 6m3-9a8 8 0 0 1 0 12"/>',
    muted:'<path d="M11 5 6 9H3v6h3l5 4zm5 4 5 6m0-6-5 6"/>'
};

function icon(el, name) {
    if (el.dataset.rendered === name) return;
    el.dataset.rendered = name;
    el.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' + icons[name] + '</svg>';
}
document.querySelectorAll('[data-icon]').forEach(el => icon(el, el.dataset.icon));

let snapshot = {};
let receivedAt = 0;
let busy = false;
let scrubbing = false;
let artworkKey;
let lyricsKey;
let lyrics = [];
let lyricIndex = -1;
let wordIndex = -1;
let followLyrics = true;
let lyricsOffset = 0;
let offsetKey;
let noticeTimer;
let lastSnapshotRequest = 0;
const enabledControls = ['previous', 'play', 'next', 'shuffle', 'repeat', 'favorite'];

function savedNumber(key, fallback) {
    try { return Number(localStorage.getItem(key) ?? fallback); }
    catch { return fallback; }
}

let desiredVolume;
let restoreVolume = 70;
let volumeTimer;
let sendingVolume = false;
function renderVolume() {
    const available = Number.isInteger(snapshot.masterVolume);
    const volume = desiredVolume ?? snapshot.masterVolume ?? 100;
    if (volume > 0) restoreVolume = volume;
    $('volume').value = volume;
    $('volume-value').textContent = volume + '%';
    $('volume').disabled = $('mute').disabled = !available;
    $('mute').setAttribute('aria-pressed', String(volume === 0));
    $('mute').setAttribute('aria-label', volume ? '全部静音' : '恢复总音量');
    $('mute').title = $('mute').getAttribute('aria-label');
    icon($('mute'), volume ? 'volume' : 'muted');
}

async function sendVolume() {
    if (sendingVolume || desiredVolume === undefined) return;
    sendingVolume = true;
    const value = desiredVolume;
    try {
        const response = await fetch('volume', { method:'POST', headers:{ 'Content-Type':'application/json' },
            body:JSON.stringify({ value }), signal:AbortSignal.timeout?.(3500) });
        if (!response.ok) throw Error('Volume not applied');
        if (desiredVolume === value) {
            desiredVolume = undefined;
            snapshot.masterVolume = value;
        }
        await readPlayer();
    } catch {
        if (desiredVolume === value) desiredVolume = undefined;
        showNotice('未能调整总音量');
    } finally {
        sendingVolume = false;
        renderVolume();
        if (desiredVolume !== undefined) sendVolume();
    }
}

function requestVolume(value, immediately = false) {
    desiredVolume = value;
    renderVolume();
    clearTimeout(volumeTimer);
    if (immediately) sendVolume();
    else volumeTimer = setTimeout(sendVolume, 100);
}
$('volume').addEventListener('input', () => requestVolume(Number($('volume').value)));
$('volume').addEventListener('change', () => { clearTimeout(volumeTimer); sendVolume(); });
$('mute').addEventListener('click', () => requestVolume(Number($('volume').value) > 0 ? 0 : restoreVolume, true));

function parseLyrics(raw) {
    const lines = raw.replace(/^\uFEFF/, '').split(/\r?\n/);
    const offset = Number(raw.match(/\[offset:\s*([+-]?\d+)\s*\]/i)?.[1] ?? 0) / 1000;
    const timestamp = (minute, second, fraction) => 60 * Number(minute) + Number(second) + Number('0.' + (fraction || '0'));
    const wordTag = /<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>/g;
    const timed = [];
    const plain = [];
    for (const line of lines) {
        const stamps = Array.from(line.matchAll(/\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]/g));
        const content = line.replace(/\[(?:\d{1,3}:\d{2}(?:[.:]\d{1,3})?|[a-z]+:[^\]]*)\]/gi, '').trim();
        const text = content.replace(wordTag, '').trim();
        if (!stamps.length) { if (text) plain.push({ text }); continue; }
        const tags = Array.from(content.matchAll(wordTag));
        const base = timestamp(...stamps[0].slice(1));
        for (const [, minute, second, fraction] of stamps) {
            const start = timestamp(minute, second, fraction);
            const words = tags.map((tag, index) => ({
                time: Math.max(0, timestamp(...tag.slice(1)) + start - base - offset),
                text: content.slice(tag.index + tag[0].length, tags[index + 1]?.index)
            })).filter(word => word.text);
            if (tags.length && tags[0].index > 0) words.unshift({ time:Math.max(0, start - offset), text:content.slice(0, tags[0].index) });
            timed.push({ time: Math.max(0, start - offset), text, words });
        }
    }
    timed.sort((a,b) => a.time - b.time);
    return timed.some(line => line.text) ? timed : plain;
}

function showLyricsOffset() {
    $('lyrics-adjust').value = lyricsOffset;
    $('lyrics-adjust-value').textContent = (lyricsOffset > 0 ? '+' : '') + lyricsOffset + ' ms';
    $('lyrics-adjust').setAttribute('aria-valuetext', lyricsOffset === 0 ? '无校准' :
        (lyricsOffset < 0 ? '提前 ' : '推迟 ') + Math.abs(lyricsOffset) + ' 毫秒');
}
$('lyrics-adjust').addEventListener('input', () => {
    lyricsOffset = Number($('lyrics-adjust').value);
    showLyricsOffset();
    if (offsetKey) {
        try { localStorage.setItem(offsetKey, lyricsOffset); } catch {}
    }
    updatePosition();
});

function centerLyric(line, smooth = true) {
    if (!line?.el) return;
    const box = $('lyrics');
    const current = line.el.getBoundingClientRect();
    const top = box.scrollTop + current.top - box.getBoundingClientRect().top + current.height / 2 - box.clientHeight / 2;
    box.scrollTo({ top:Math.max(0, top), behavior:smooth && !matchMedia('(prefers-reduced-motion: reduce)').matches ? 'smooth' : 'instant' });
}

function pauseFollowing() {
    if ($('lyrics').dataset.mode !== 'timed' || !followLyrics) return;
    followLyrics = false;
    const box = $('lyrics');
    box.scrollTo({ top:box.scrollTop, behavior:'instant' });
    $('follow-lyrics').hidden = false;
}
$('lyrics').addEventListener('wheel', pauseFollowing, { passive:true });
$('lyrics').addEventListener('touchmove', pauseFollowing, { passive:true });
$('lyrics').addEventListener('keydown', event => {
    if (['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End'].includes(event.key)) pauseFollowing();
});
$('follow-lyrics').addEventListener('click', () => {
    followLyrics = true;
    $('follow-lyrics').hidden = true;
    centerLyric(lyrics[lyricIndex]);
});

function renderLyrics() {
    const key = JSON.stringify([snapshot.id, snapshot.title, snapshot.lyrics, snapshot.lyricsSource,
        snapshot.lyricsPending, snapshot.lyricsLookupFailed, snapshot.onlineLyrics, snapshot.status, snapshot.controls]);
    if (lyricsKey === key) return;
    lyricsKey = key;
    lyrics = parseLyrics(snapshot.lyrics || '');
    lyricIndex = -1;
    wordIndex = -1;
    followLyrics = true;
    const box = $('lyrics');
    const timedLyrics = lyrics.some(line => Number.isFinite(line.time));
    box.dataset.mode = timedLyrics ? 'timed' : 'plain';
    box.tabIndex = lyrics.length ? 0 : -1;
    box.replaceChildren();
    box.scrollTop = 0;
    $('follow-lyrics').hidden = true;
    const source = ({ local:'本地', music:'音乐 App', lrclib:'LRCLIB', demo:'测试' })[snapshot.lyricsSource];
    $('lyrics-source').textContent = lyrics.length ? [timedLyrics ? '同步歌词' : '纯文本', source].filter(Boolean).join(' · ') : '';
    for (const id of ['lyrics-adjust-label', 'lyrics-adjust-readout', 'lyrics-adjust']) $(id).hidden = !timedLyrics;
    const track = snapshot.id || [snapshot.title, snapshot.artist, snapshot.album].join('|');
    offsetKey = timedLyrics ? 'lancast-lyrics-offset:' + track : undefined;
    lyricsOffset = offsetKey ? Math.min(3000, Math.max(-3000, savedNumber(offsetKey, 0) || 0)) : 0;
    showLyricsOffset();
    if (!lyrics.length) {
        const message = document.createElement('p');
        message.textContent = snapshot.lyricsPending ? '正在查找歌词' : snapshot.status !== 'ready' ? '暂无歌词' :
            snapshot.lyricsLookupFailed ? '在线歌词服务暂不可用，可在 Mac 加载 LRC 文件' :
                snapshot.onlineLyrics ? '未找到匹配歌词，可在 Mac 加载 LRC 文件' : '在线歌词未开启，可在 Mac 开启或加载 LRC 文件';
        box.append(message);
    }
    lyrics.forEach(line => {
        if (!line.text) return;
        const timed = Number.isFinite(line.time);
        const el = document.createElement(timed ? 'button' : 'div');
        el.className = 'lyric';
        if (line.words?.length) {
            for (const word of line.words) {
                word.el = document.createElement('span');
                word.el.className = 'word';
                word.el.textContent = word.text;
                el.append(word.el);
            }
        } else { el.textContent = line.text; }
        if (timed) {
            el.disabled = !snapshot.controls;
            el.addEventListener('click', () => command('seek', line.time));
        }
        line.el = el;
        box.append(el);
    });
}

function tintCover() {
    const art = $('artwork');
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 32;
    const context = canvas.getContext('2d', { willReadFrequently:true });
    if (!context || !art.naturalWidth) return;
    context.drawImage(art, 0, 0, 32, 32);
    const pixels = context.getImageData(0, 0, 32, 32).data;
    const hues = Array(12).fill(0);
    for (let i = 0; i < pixels.length; i += 4) {
        const [r, g, b] = [pixels[i], pixels[i+1], pixels[i+2]].map(x => x / 255);
        const max = Math.max(r,g,b), min = Math.min(r,g,b), delta = max - min;
        if (delta < 0.075 || max < .15 || min > .85) continue;
        const hue = ((60 * (max === r ? (g-b)/delta : max === g ? (b-r)/delta + 2 : (r-g)/delta + 4) + 360) % 360);
        hues[Math.floor(hue / 30)] += delta * Math.sqrt(max);
    }
    const peak = Math.max(...hues);
    const hue = peak > 0 ? hues.indexOf(peak) * 30 + 15 : 150;
    document.documentElement.style.setProperty('--tone', hue + ' ' + (peak > 3 ? 39 : 12) + '% 24%');
    document.documentElement.style.setProperty('--accent', hue + ' ' + (peak > 3 ? 75 : 18) + '% 78%');
}
$('artwork').addEventListener('load', tintCover);
$('artwork').addEventListener('error', () => {
    if (!$('artwork').src.endsWith('/cover.png')) $('artwork').src = 'cover.png';
});
if ($('artwork').complete) tintCover();

function position() {
    let seconds = snapshot.position || 0;
    if (snapshot.playing) {
        const time = performance.now();
        const offset = window.lancastAudio.clockOffset;
        const elapsed = offset !== null && Number.isFinite(snapshot.time) ? time + offset - snapshot.time : time - receivedAt;
        const outputDelay = window.lancastAudio.outputDelay ?? ((snapshot.delay || 0) + window.lancastAudio.outputCorrection);
        seconds += (elapsed - outputDelay) / 1000;
    }
    return Math.max(0, Math.min(snapshot.duration || 0, seconds));
}

function timeText(seconds) {
    const whole = Math.max(0, Math.floor(seconds));
    return Math.floor(whole / 60) + ':' + String(whole % 60).padStart(2, '0');
}

function updatePosition() {
    const pos = scrubbing ? Number($('seek').value) : position();
    if (!scrubbing) $('seek').value = pos;
    $('elapsed').textContent = timeText(pos);
    $('remaining').textContent = snapshot.duration ? '−' + timeText(snapshot.duration - pos) : '0:00';
    const lyricsTime = pos - lyricsOffset / 1000;
    let low = 0, high = lyrics.length;
    while (low < high) {
        const mid = (low + high) >>> 1;
        if (lyrics[mid].time <= lyricsTime) low = mid + 1;
        else high = mid;
    }
    const index = low - 1;
    if (index !== lyricIndex) {
        const previous = lyrics[lyricIndex];
        previous?.el?.classList.remove('current');
        previous?.el?.removeAttribute('aria-current');
        previous?.words?.forEach(word => word.el?.classList.remove('sung'));
        lyricIndex = index;
        wordIndex = -1;
        const current = lyrics[index];
        if (current?.el) {
            current.el.classList.add('current');
            current.el.setAttribute('aria-current', 'true');
            if (followLyrics) centerLyric(current);
        }
    }
    const words = lyrics[index]?.words;
    if (words?.length) {
        let last = -1;
        for (let i = 0; i < words.length && words[i].time <= lyricsTime; i++) last = i;
        if (last !== wordIndex) {
            words.forEach((word, i) => word.el.classList.toggle('sung', i <= last));
            wordIndex = last;
        }
    }
}

function render() {
    const ready = snapshot.status === 'ready';
    $('room-name').textContent = snapshot.roomName || 'LanCast';
    $('track').textContent = ready ? snapshot.title : 'Mac 系统音频';
    $('byline').textContent = ready ? [snapshot.artist, snapshot.album].filter(Boolean).join(' · ') :
        ({ closed:'音乐 App 未打开', empty:'音乐 App 尚未选中歌曲', permission:'Mac 上需要允许控制音乐 App', unavailable:'暂时读不到音乐 App' })[snapshot.status] || '';
    if (artworkKey !== snapshot.art) {
        artworkKey = snapshot.art;
        $('artwork').src = artworkKey ? 'art/' + encodeURIComponent(artworkKey) : 'cover.png';
        $('artwork').alt = artworkKey ? (snapshot.album || snapshot.title) + ' 封面' : 'LanCast 封面';
    }
    window.lancastAudio.updateMetadata(ready ? { title:snapshot.title, artist:snapshot.artist, album:snapshot.album,
        artwork:artworkKey ? 'art/' + encodeURIComponent(artworkKey) : 'cover.png' } : {});
    for (const id of enabledControls) $(id).disabled = !snapshot.controls || busy || (id === 'favorite' && snapshot.favorite == null);
    $('seek').disabled = !snapshot.controls || busy || !(snapshot.duration > 0);
    $('seek').max = snapshot.duration || 1;
    const playLabel = snapshot.playing ? '暂停' : '播放';
    $('play').title = playLabel;
    $('play').setAttribute('aria-label', playLabel);
    icon($('play'), snapshot.playing ? 'pause' : 'play');
    $('shuffle').setAttribute('aria-pressed', String(!!snapshot.shuffled));
    $('favorite').setAttribute('aria-pressed', String(!!snapshot.favorite));
    const repeat = snapshot.repeatMode || 'off';
    $('repeat').dataset.repeat = repeat;
    $('repeat').setAttribute('aria-pressed', String(repeat !== 'off'));
    $('repeat').title = ({ off:'不循环', all:'列表循环', one:'单曲循环' })[repeat] || '循环播放';
    renderVolume();
    renderLyrics();
    updatePosition();
}

async function readPlayer() {
    const id = ++lastSnapshotRequest;
    try {
        const response = await fetch('player', { cache:'no-store', signal:AbortSignal.timeout?.(3500) });
        if (!response.ok) throw Error('Player unavailable');
        const data = await response.json();
        if (id !== lastSnapshotRequest) return;
        if (data.title !== snapshot.title || data.id !== snapshot.id) scrubbing = false;
        snapshot = data;
        receivedAt = performance.now();
    } catch {
        if (id !== lastSnapshotRequest) return;
        snapshot = {};
    }
    render();
}

function showNotice(message) {
    $('notice').textContent = message;
    $('notice').hidden = false;
    clearTimeout(noticeTimer);
    noticeTimer = setTimeout(() => { $('notice').hidden = true; }, 3600);
}

async function command(action, value) {
    if (!snapshot.controls || busy) return;
    busy = true;
    render();
    try {
        const response = await fetch('command', { method:'POST', headers:{ 'Content-Type':'application/json' },
            body:JSON.stringify({ action, value }), signal:AbortSignal.timeout?.(5500) });
        if (!response.ok) throw Error('Command not applied');
        await readPlayer();
    } catch {
        showNotice('Mac 未执行播放操作');
    } finally {
        busy = false;
        render();
    }
}

for (const id of enabledControls) $(id).addEventListener('click', () => command(id === 'play' && snapshot.playing ? 'pause' : id));
$('seek').addEventListener('input', () => { scrubbing = true; updatePosition(); });
$('seek').addEventListener('change', () => {
    const target = Number($('seek').value);
    scrubbing = false;
    command('seek', target);
});
readPlayer();
setInterval(() => { if (!document.hidden && !busy) readPlayer(); }, 750);
setInterval(updatePosition, 140);
document.addEventListener('visibilitychange', () => { if (!document.hidden) readPlayer(); });
