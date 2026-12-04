package com.lancast.receiver;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

public final class ReceiverCheck {
    public static void main(String[] args) throws Exception {
        checkTimeline();
        checkStartupClock();
        if (args.length == 0) return;
        Process mac = new ProcessBuilder(args[0], "--self-test").redirectError(ProcessBuilder.Redirect.INHERIT).start();
        try (BufferedReader output = new BufferedReader(new InputStreamReader(mac.getInputStream()))) {
            String link = output.readLine();
            if (link == null) throw new AssertionError("Mac broadcaster exited");
            checkStream(link);
        } finally {
            mac.destroyForcibly();
            mac.waitFor();
        }
    }

    private static void checkStartupClock() {
        for (double offset : new double[] {-2400, 2400}) {
            Timeline timeline = new Timeline();
            double firstOutput = 4000;
            float[] out = new float[480 * 2];
            out[500] = 1;
            timeline.render(firstOutput - 0.25, 0, 48000, out);
            if (out[500] != 0) throw new AssertionError("Output must be silent before clock sync");
            timeline.updateClock(offset);
            ByteBuffer packet = ByteBuffer.allocate(16 + 480 * 8).order(ByteOrder.LITTLE_ENDIAN);
            packet.putDouble((firstOutput + offset) * 1000).putDouble(48000);
            for (int i = 0; i < 480; i++) packet.putFloat(0.25f).putFloat(-0.5f);
            packet.flip();
            if (!timeline.insert(packet, firstOutput - 0.24)) throw new AssertionError("First audio packet rejected");
            timeline.render(firstOutput, 0, 48000, out);
            if (out[500] != 0.25f || out[501] != -0.5f) {
                throw new AssertionError("First calibrated packet was received but rendered as silence");
            }
        }
        System.out.println("Output started before clock sync plays the first scheduled PCM block");
    }

    private static void checkTimeline() {
        String token = String.format("%064d", 0);
        ReceiverLink link = new ReceiverLink("http://192.168.0.2:8080/" + token + "/");
        if (!link.clock.getPath().equals("/" + token + "/clock")) throw new AssertionError("Clock path");
        ReceiverLink named = new ReceiverLink("http://Mac-2.LOCAL:51942/" + token);
        if (!named.player.toString().equals("http://mac-2.local:51942/" + token + "/#control")) {
            throw new AssertionError("Player hostname must match WebView normalization");
        }
        ReceiverLink defaultPort = new ReceiverLink("http://Mac-2.local:80/" + token);
        if (defaultPort.player.getPort() != -1) throw new AssertionError("Default HTTP port normalization");
        try {
            new ReceiverLink("http://192.168.0.2/" + token + "/?q=1");
            throw new AssertionError("Accepted query parameters");
        } catch (IllegalArgumentException expected) { }

        Timeline timeline = new Timeline();
        timeline.updateClock(0);
        ByteBuffer packet = ByteBuffer.allocate(16 + 480 * 8).order(ByteOrder.LITTLE_ENDIAN);
        packet.putDouble(2000).putDouble(48000);
        for (int i = 0; i < 480; i++) packet.putFloat(0.25f).putFloat(-0.5f);
        packet.flip();
        if (timeline.insert(packet, 3) || !timeline.insert(packet, 1.8)) throw new AssertionError("Packet deadline");
        float[] out = new float[480 * 2];
        timeline.render(2.0, 0, 48000, out);
        if (out[500] != 0.25f || out[501] != -0.5f) throw new AssertionError("Stereo PCM mismatch");
        timeline.render(2.1, 0, 48000, out);
        if (out[500] != 0 || out[501] != 0) throw new AssertionError("Expected silence for a gap");
        System.out.println("Link validation, PCM timing, stereo channels and missing-packet silence passed");
    }

    private static void checkStream(String link) throws Exception {
        CountDownLatch connected = new CountDownLatch(1);
        Receiver receiver = new Receiver(new ReceiverLink(link), new Receiver.Listener() {
            @Override public void status(String status) {
                if (status.equals("正在收听")) connected.countDown();
            }
            @Override public void failed() { }
        });
        receiver.timeline.render(Receiver.now(), 0, 48000, new float[960]);
        receiver.start();
        try {
            if (!connected.await(8, TimeUnit.SECONDS)) throw new AssertionError("No Mac audio packets arrived");
            float[] samples = new float[960];
            int nonzeroBlocks = 0;
            double firstPulse = 0, lastPulse = 0;
            for (int i = 0; i < 500; i++) {
                double now = Receiver.now();
                receiver.timeline.render(now, 0, 48000, samples);
                for (float sample : samples) {
                    if (Math.abs(sample) <= 0.08) continue;
                    if (nonzeroBlocks++ == 0) firstPulse = now;
                    lastPulse = now;
                    break;
                }
                Thread.sleep(10);
            }
            // The Mac's fixture plays one short tone burst per second.
            if (nonzeroBlocks < 10 || lastPulse - firstPulse < 3.9) {
                throw new AssertionError("Insufficient Mac tone bursts: " + nonzeroBlocks);
            }
            System.out.printf("Mac clock + WebSocket PCM passed (%d tone blocks across %.1f seconds)%n",
                    nonzeroBlocks, lastPulse - firstPulse);
        } finally {
            receiver.stop();
        }
    }
}
