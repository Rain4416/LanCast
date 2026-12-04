package com.lancast.receiver;

import java.net.URI;
import java.util.Locale;
import java.util.regex.Pattern;

final class ReceiverLink {
    private static final Pattern PATH = Pattern.compile("/[0-9a-f]{64}/?");
    final URI clock;
    final URI stream;
    final URI player;

    ReceiverLink(String input) {
        URI uri = URI.create(input.trim());
        String path = uri.getRawPath();
        if (!"http".equalsIgnoreCase(uri.getScheme()) || uri.getHost() == null || path == null
                || !PATH.matcher(path).matches() || uri.getRawUserInfo() != null
                || uri.getRawQuery() != null || uri.getRawFragment() != null
                || uri.getPort() == 0 || uri.getPort() > 65535) {
            throw new IllegalArgumentException("Invalid LanCast link");
        }
        String authority = uri.getHost().toLowerCase(Locale.ROOT);
        if (uri.getPort() != -1 && uri.getPort() != 80) authority += ":" + uri.getPort();
        String token = path.substring(1, 65);
        player = URI.create("http://" + authority + "/" + token + "/#control");
        clock = URI.create("http://" + authority + "/" + token + "/clock");
        stream = URI.create("ws://" + authority + "/" + token + "/stream");
    }
}
