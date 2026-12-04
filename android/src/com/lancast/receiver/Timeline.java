package com.lancast.receiver;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;

final class Timeline {
    private static final int CAPACITY = 1 << 19;
    private static final int MASK = CAPACITY - 1;
    private final long[] tags = new long[CAPACITY];
    private final float[] samples = new float[CAPACITY * 2];
    private double anchor = Double.NaN, rate, offset = Double.NaN, currentOffset = Double.NaN;
    private long end;
    private float lastLeft, lastRight, fromLeft, fromRight;
    private boolean missing = true;
    private int fade;

    Timeline() { Arrays.fill(tags, Long.MIN_VALUE); }

    synchronized void updateClock(double offset) { this.offset = offset; }

    synchronized boolean insert(ByteBuffer message, double receivedAt) {
        int bytes = message.remaining();
        if (Double.isNaN(offset) || bytes < 24 || bytes > 192016 || (bytes - 16) % 8 != 0) return false;
        ByteBuffer packet = message.slice().order(ByteOrder.LITTLE_ENDIAN);
        double deadline = packet.getDouble() / 1000;
        double newRate = packet.getDouble();
        int count = (bytes - 16) / 8;
        double now = receivedAt + offset;
        if (!Double.isFinite(deadline) || deadline < 0 || deadline > 1e10
                || !(newRate >= 8000 && newRate <= 192000)
                || deadline + count / newRate <= now || deadline >= now + 1.5) return false;
        if (rate != newRate) {
            Arrays.fill(tags, Long.MIN_VALUE);
            rate = newRate;
            anchor = Double.NaN;
        }
        if (Double.isNaN(anchor)) {
            end = Math.round(deadline * rate);
            anchor = deadline - end / rate;
        }
        long predicted = Math.round((deadline - anchor) * rate);
        long start = Math.abs(predicted - end) <= 1 ? end : predicted;
        // Store the absolute frame on each slot so a gap cannot replay wrapped audio.
        for (int i = 0; i < count; i++) {
            long frame = start + i;
            int slot = (int) frame & MASK;
            samples[2 * slot] = sanitize(packet.getFloat());
            samples[2 * slot + 1] = sanitize(packet.getFloat());
            tags[slot] = frame;
        }
        end = Math.max(end, start + count);
        return true;
    }

    synchronized void render(double localTime, double trim, int outputRate, float[] out) {
        if (Double.isNaN(offset)) {
            Arrays.fill(out, 0f);
            return;
        }
        int frames = out.length / 2;
        int fadeFrames = outputRate / 500;
        double duration = frames / (double) outputRate;
        if (Double.isNaN(currentOffset)) currentOffset = offset;
        double stepLimit = duration * 0.003;
        double change = Math.max(-stepLimit, Math.min(stepLimit, offset - currentOffset));
        double first = (localTime + currentOffset - trim - anchor) * rate;
        double step = rate / outputRate * (1 + change / duration);
        currentOffset += change;
        for (int i = 0; i < frames; i++) {
            double position = first + i * step;
            long frame = (long) Math.floor(position);
            int slot = (int) frame & MASK;
            int next = (slot + 1) & MASK;
            boolean gap = !Double.isFinite(position) || tags[slot] != frame;
            float left = 0, right = 0;
            if (!gap) {
                left = samples[2 * slot];
                right = samples[2 * slot + 1];
                if (tags[next] == frame + 1) {
                    float mix = (float) (position - frame);
                    left += (samples[2 * next] - left) * mix;
                    right += (samples[2 * next + 1] - right) * mix;
                }
            }
            if (missing != gap) {
                missing = gap;
                fade = fadeFrames;
                fromLeft = lastLeft;
                fromRight = lastRight;
            }
            if (fade > 0) {
                float weight = --fade / (float) fadeFrames;
                left += (fromLeft - left) * weight;
                right += (fromRight - right) * weight;
            }
            out[2 * i] = lastLeft = left;
            out[2 * i + 1] = lastRight = right;
        }
    }

    private static float sanitize(float value) {
        return Float.isFinite(value) ? Math.max(-1f, Math.min(1f, value)) : 0f;
    }
}
