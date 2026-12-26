package com.lancast.receiver;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTimestamp;
import android.media.AudioTrack;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.Process;

public final class PlaybackService extends Service {
    static final String START = "com.lancast.receiver.START";
    static final String STOP = "com.lancast.receiver.STOP";
    private static final String CHANNEL = "listening";
    private static final int RATE = 48000;
    private static final int OUTPUT_BUFFER_MS = 60;
    private static final AudioAttributes ATTRIBUTES = new AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build();
    static volatile boolean active;
    static volatile double trimSeconds;
    static volatile String status = "未连接";

    private final Handler ui = new Handler(Looper.getMainLooper());
    private AudioManager audio;
    private AudioFocusRequest focus;
    private PowerManager.WakeLock wake;
    private MediaSession media;
    private Receiver receiver;
    private volatile int generation;

    @Override public void onCreate() {
        super.onCreate();
        audio = getSystemService(AudioManager.class);
        getSystemService(NotificationManager.class).createNotificationChannel(new NotificationChannel(
                CHANNEL, "LanCast 播放", NotificationManager.IMPORTANCE_LOW));
        media = new MediaSession(this, "LanCast");
        media.setCallback(new MediaSession.Callback() {
            @Override public void onStop() { finishSession("已停止"); }
            @Override public void onPause() { finishSession("已停止"); }
        });
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || !START.equals(intent.getAction())) {
            finishSession("已停止");
            return START_NOT_STICKY;
        }
        clearSession();
        ReceiverLink link;
        try { link = new ReceiverLink(intent.getStringExtra("link")); }
        catch (IllegalArgumentException | NullPointerException invalid) {
            finishSession("收听链接无效");
            return START_NOT_STICKY;
        }
        active = true;
        status = "正在连接…";
        media.setActive(true);
        updateMedia(PlaybackState.STATE_BUFFERING);
        startForeground(1, notification());
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(ATTRIBUTES).setWillPauseWhenDucked(true)
                .setOnAudioFocusChangeListener(change -> {
                    if (change < 0 && active) finishSession("音频被中断，点开始收听重连");
                }, ui).build();
        if (audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
            finishSession("当前无法播放音频");
            return START_NOT_STICKY;
        }
        wake = getSystemService(PowerManager.class).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "LanCast:Playback");
        wake.acquire();
        int run = generation;
        receiver = new Receiver(link, new Receiver.Listener() {
            @Override public void status(String next) {
                ui.post(() -> {
                    if (run != generation) return;
                    PlaybackService.status = next;
                    updateMedia(next.equals("正在收听") ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_BUFFERING);
                    getSystemService(NotificationManager.class).notify(1, notification());
                });
            }
            @Override public void failed() {
                ui.post(() -> {
                    if (run == generation) finishSession("连接中断，请检查 Wi-Fi 和 Mac 广播");
                });
            }
        });
        Receiver current = receiver;
        current.start();
        new Thread(() -> play(current.timeline, run), "LanCast audio").start();
        return START_NOT_STICKY;
    }

    private void play(Timeline timeline, int run) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO);
        AudioTrack track = null;
        try {
            int min = AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_FLOAT);
            if (min <= 0) throw new IllegalStateException("Unsupported audio format");
            track = new AudioTrack.Builder().setAudioAttributes(ATTRIBUTES)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(RATE)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                            .setEncoding(AudioFormat.ENCODING_PCM_FLOAT).build())
                    .setBufferSizeInBytes(Math.max(min, RATE * OUTPUT_BUFFER_MS / 1000 * 2 * Float.BYTES))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build();
            if (run != generation) return;
            track.play();
            float[] block = new float[RATE / 100 * 2];
            AudioTimestamp stamp = new AudioTimestamp();
            long frames = 0, lastHead = 0, wraps = 0;
            double nextBlockAt = Double.NaN;
            while (run == generation) {
                double now = Receiver.now();
                double predicted;
                if (track.getTimestamp(stamp) && stamp.nanoTime > 0 && now - stamp.nanoTime / 1e9 < 0.5) {
                    predicted = stamp.nanoTime / 1e9 + (frames - stamp.framePosition) / (double) RATE;
                } else {
                    long head = Integer.toUnsignedLong(track.getPlaybackHeadPosition());
                    if (head < lastHead && lastHead - head > 0x80000000L) wraps += 1L << 32;
                    lastHead = head;
                    predicted = now + Math.max(0, frames - (head + wraps)) / (double) RATE;
                }
                if (Double.isNaN(nextBlockAt) || Math.abs(predicted - nextBlockAt) > 0.07) nextBlockAt = predicted;
                else nextBlockAt += Math.max(-0.00008, Math.min(0.00008, (predicted - nextBlockAt) * 0.08));
                timeline.render(nextBlockAt, trimSeconds, RATE, block);
                for (int written = 0; written < block.length && run == generation;) {
                    int count = track.write(block, written, block.length - written, AudioTrack.WRITE_BLOCKING);
                    if (count <= 0) throw new IllegalStateException("Audio output stopped");
                    written += count;
                    frames += count / 2;
                }
                nextBlockAt += block.length / (2.0 * RATE);
            }
        } catch (RuntimeException unavailable) {
            ui.post(() -> {
                if (run == generation) finishSession("当前扬声器无法播放");
            });
        } finally {
            if (track != null) track.release();
        }
    }

    private Notification notification() {
        int pendingFlags = PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT;
        PendingIntent open = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), pendingFlags);
        PendingIntent stop = PendingIntent.getService(this, 1,
                new Intent(this, PlaybackService.class).setAction(STOP), pendingFlags);
        return new Notification.Builder(this, CHANNEL).setSmallIcon(android.R.drawable.ic_media_play)
                .setContentTitle("LanCast").setContentText(status).setContentIntent(open).setOngoing(true)
                .setStyle(new Notification.MediaStyle().setMediaSession(media.getSessionToken()).setShowActionsInCompactView(0))
                .addAction(new Notification.Action.Builder(null, "停止", stop).build()).build();
    }

    private void updateMedia(int state) {
        media.setPlaybackState(new PlaybackState.Builder().setActions(PlaybackState.ACTION_STOP | PlaybackState.ACTION_PAUSE)
                .setState(state, PlaybackState.PLAYBACK_POSITION_UNKNOWN, state == PlaybackState.STATE_PLAYING ? 1f : 0f).build());
    }

    private void clearSession() {
        generation++;
        if (receiver != null) { receiver.stop(); receiver = null; }
        if (focus != null) { audio.abandonAudioFocusRequest(focus); focus = null; }
        if (wake != null) { wake.release(); wake = null; }
        active = false;
    }

    private void finishSession(String reason) {
        clearSession();
        status = reason;
        updateMedia(PlaybackState.STATE_STOPPED);
        media.setActive(false);
        stopForeground(STOP_FOREGROUND_REMOVE);
        stopSelf();
    }

    @Override public void onDestroy() {
        clearSession();
        media.release();
        super.onDestroy();
    }

    @Override public IBinder onBind(Intent intent) { return null; }
}
