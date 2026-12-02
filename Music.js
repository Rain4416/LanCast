function run(args) {
    const music = Application('com.apple.Music');
    if (!music.running()) return JSON.stringify({ status: 'closed' });
    const read = (fn, fallback) => { try { return fn() ?? fallback; } catch (_) { return fallback; } };
    const action = args[0];
    switch (action) {
        case 'play': music.play(); break;
        case 'pause': music.pause(); break;
        case 'previous': music.previousTrack(); break;
        case 'next': music.nextTrack(); break;
        case 'seek': music.playerPosition = Number(args[1]); break;
        case 'shuffle': music.shuffleEnabled = !music.shuffleEnabled(); break;
        case 'repeat': {
            const current = music.songRepeat();
            music.songRepeat = current === 'off' ? 'all' : current === 'all' ? 'one' : 'off';
            break;
        }
        case 'favorite': {
            const track = music.currentTrack;
            track.favorited = !track.favorited();
            break;
        }
    }
    if (action === 'details') {
        return JSON.stringify({ id: read(() => music.currentTrack.persistentID(), ''),
            title: read(() => music.currentTrack.name(), ''), lyrics: read(() => music.currentTrack.lyrics(), '') });
    }
    const playing = music.playerState() === 'playing';
    const track = music.currentTrack;
    const title = read(() => track.name(), '');
    if (!title) return JSON.stringify({ status: 'empty', repeatMode: read(() => music.songRepeat(), 'off'),
        shuffled: read(() => music.shuffleEnabled(), false) });
    return JSON.stringify({ status: 'ready', title, artist: read(() => track.artist(), ''),
        album: read(() => track.album(), ''), id: read(() => track.persistentID(), ''),
        duration: read(() => track.duration(), 0), position: read(() => music.playerPosition(), 0), playing,
        shuffled: read(() => music.shuffleEnabled(), false), repeatMode: read(() => music.songRepeat(), 'off'),
        favorite: read(() => track.favorited(), null) });
}
