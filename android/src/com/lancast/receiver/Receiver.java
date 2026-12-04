package com.lancast.receiver;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.Proxy;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import org.java_websocket.client.WebSocketClient;
import org.java_websocket.drafts.Draft_6455;
import org.java_websocket.extensions.IExtension;
import org.java_websocket.protocols.IProtocol;
import org.java_websocket.protocols.Protocol;

final class Receiver {
    final Timeline timeline = new Timeline();
    private final ReceiverLink link;
    private final Listener listener;
    private final Thread worker;
    private volatile boolean running = true;
    private boolean received;

    interface Listener {
        void status(String status);
        void failed();
    }

    Receiver(ReceiverLink link, Listener listener) {
        this.link = link;
        this.listener = listener;
        worker = new Thread(this::run, "LanCast network");
    }

    void start() { worker.start(); }

    void stop() {
        running = false;
        worker.interrupt();
    }

    static double now() { return System.nanoTime() / 1e9; }

    private void run() {
        int[] retryDelays = { 200, 500, 1000, 2000 };
        try {
            for (int attempt = 0; attempt <= retryDelays.length && running; attempt++) {
                try {
                    timeline.updateClock(calibrate(5));
                    if (!running) return;
                    stream();
                } catch (IOException failure) {
                    if (!running) return;
                }
                if (received) { attempt = 0; received = false; }
                if (attempt == retryDelays.length || !running) break;
                listener.status("正在重新连接…");
                Thread.sleep(retryDelays[attempt]);
            }
            if (running) listener.failed();
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
        }
    }

    private void stream() throws InterruptedException {
        Stream socket = new Stream();
        try {
            socket.connect();
            double nextClock = now() + 5;
            while (running && !socket.closed && now() - socket.lastPacket < 4) {
                if (socket.ready && !received) {
                    received = true;
                    listener.status("正在收听");
                }
                if (socket.ready && now() >= nextClock) {
                    try { timeline.updateClock(calibrate(3)); }
                    catch (IOException ignored) { /* The stream can continue with the previous offset. */ }
                    nextClock = now() + 5;
                }
                Thread.sleep(100);
            }
        } finally {
            socket.abort();
        }
    }

    private double calibrate(int count) throws IOException {
        List<double[]> samples = new ArrayList<>();
        for (int i = 0; i < count && running; i++) {
            HttpURLConnection connection = (HttpURLConnection) link.clock.toURL().openConnection(Proxy.NO_PROXY);
            connection.setInstanceFollowRedirects(false);
            connection.setConnectTimeout(1600);
            connection.setReadTimeout(1600);
            connection.setUseCaches(false);
            double sent = now();
            try {
                if (connection.getResponseCode() != 200) throw new IOException("Clock unavailable");
                try (InputStream input = connection.getInputStream()) {
                    ByteArrayOutputStream bytes = new ByteArrayOutputStream(48);
                    for (int value; (value = input.read()) >= 0;) {
                        if (bytes.size() == 64) throw new IOException("Invalid clock response");
                        bytes.write(value);
                    }
                    double arrived = now();
                    double server = Double.parseDouble(new String(bytes.toByteArray(), StandardCharsets.US_ASCII)) / 1000;
                    if (Double.isFinite(server) && server >= 0 && server < 1e10) {
                        samples.add(new double[] {arrived - sent, server - (sent + arrived) / 2});
                    }
                }
            } catch (NumberFormatException invalid) {
                throw new IOException("Invalid clock response", invalid);
            } finally {
                connection.disconnect();
            }
        }
        if (samples.isEmpty()) throw new IOException("Clock unavailable");
        samples.sort(Comparator.comparingDouble(sample -> sample[0]));
        List<Double> offsets = new ArrayList<>();
        for (int i = 0; i < Math.min(3, samples.size()); i++) offsets.add(samples.get(i)[1]);
        offsets.sort(Double::compare);
        return offsets.get(offsets.size() / 2);
    }

    private final class Stream extends WebSocketClient {
        volatile double lastPacket = now();
        volatile boolean ready, closed;

        Stream() {
            super(link.stream, new Draft_6455(new ArrayList<IExtension>(),
                    java.util.Collections.<IProtocol>singletonList(new Protocol("")), 200000), null, 1600);
            setConnectionLostTimeout(0);
            setProxy(Proxy.NO_PROXY);
        }

        void abort() {
            closeConnection(1000, "");
            if (getSocket() != null) {
                try { getSocket().close(); }
                catch (IOException ignored) { }
            }
        }

        @Override public void onOpen(org.java_websocket.handshake.ServerHandshake handshake) { }
        @Override public void onMessage(String message) { }
        @Override public void onMessage(ByteBuffer packet) {
            double arrived = now();
            if (running && timeline.insert(packet, arrived)) {
                lastPacket = arrived;
                ready = true;
            }
        }
        @Override public void onClose(int code, String reason, boolean remote) { closed = true; }
        @Override public void onError(Exception error) { closed = true; }
    }
}
