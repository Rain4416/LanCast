(() => {
    if (window.lancastNativePlayer) return true;
    const original = document.getElementById('listen');
    const status = document.getElementById('status');
    if (!original || !status || !window.lancastAudio) return false;

    // The room's control-only page never starts browser audio.
    const button = original.cloneNode(true);
    original.replaceWith(button);
    button.hidden = false;
    button.addEventListener('click', () => { location.href = 'lancast-native://listening'; });

    let trim = 0;
    window.lancastAudio = {
        clockOffset: null,
        get outputCorrection() { return trim; },
        outputDelay: null,
        updateMetadata() {}
    };
    window.lancastNativePlayer = (listening, caption, correction) => {
        const label = listening ? '停止收听' : '开始收听';
        if (button.textContent !== label) button.textContent = label;
        button.toggleAttribute('data-listening', listening);
        if (status.textContent !== caption) status.textContent = caption;
        trim = correction;
    };
    return true;
})();
