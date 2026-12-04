package com.lancast.receiver;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.InputType;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.view.inputmethod.InputMethodManager;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.SeekBar;
import android.widget.TextView;

import java.util.Locale;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import org.json.JSONObject;

public final class MainActivity extends Activity {
    private static final int BACKGROUND = 0xff14141a;
    private static final int PRIMARY = 0xfff6f2f5;
    private static final int SECONDARY = 0xffc9bdc9;
    private static final int ACCENT = 0xffff9eb5;
    private static final long PLAYER_TIMEOUT_MS = 8000;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable refresh = new Runnable() {
        @Override public void run() {
            renderState();
            handler.postDelayed(this, 250);
        }
    };
    private EditText link;
    private Button action, paste;
    private TextView status;
    private SharedPreferences preferences;
    private long commandAt;
    private boolean pendingStart;
    private String validation;
    private ScrollView setup;
    private LinearLayout player;
    private FrameLayout playerContent;
    private LinearLayout loading;
    private WebView web;
    private Button backToPlayer;
    private String roomPage, playerScript, renderedState;
    private boolean pageReady;
    private final Runnable playerTimeout = this::showPageError;

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        preferences = getSharedPreferences("receiver", MODE_PRIVATE);
        setVolumeControlStream(android.media.AudioManager.STREAM_MUSIC);
        ScrollView scroll = new ScrollView(this);
        setup = scroll;
        scroll.setFillViewport(true);
        scroll.setBackgroundColor(BACKGROUND);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setGravity(Gravity.TOP | Gravity.CENTER_HORIZONTAL);
        page.setPadding(dp(24), dp(30), dp(24), dp(28));
        page.setFocusableInTouchMode(true);
        scroll.addView(page);

        ImageView cover = new ImageView(this);
        cover.setImageResource(R.drawable.cover);
        cover.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        page.addView(cover, new LinearLayout.LayoutParams(dp(136), dp(136)));
        TextView title = label("LanCast", 33, PRIMARY);
        title.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        title.setGravity(Gravity.CENTER);
        add(page, title, 13);
        status = label("未连接", 15, SECONDARY);
        status.setGravity(Gravity.CENTER);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(page, status, 7);

        TextView linkTitle = label("收听链接", 15, PRIMARY);
        add(page, linkTitle, 30);
        LinearLayout entry = new LinearLayout(this);
        entry.setGravity(Gravity.CENTER_VERTICAL);
        add(page, entry, 9);
        link = new EditText(this);
        link.setId(View.generateViewId());
        linkTitle.setLabelFor(link.getId());
        link.setSingleLine(true);
        link.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI);
        link.setTextColor(PRIMARY);
        link.setTextSize(15);
        link.setHintTextColor(SECONDARY);
        link.setHint("http://");
        link.setPadding(dp(13), 0, dp(13), 0);
        link.setBackground(shape(0xff25222c));
        link.setText(preferences.getString("link", ""));
        entry.addView(link, new LinearLayout.LayoutParams(0, dp(50), 1));
        paste = button("粘贴", 0xff302830, PRIMARY);
        LinearLayout.LayoutParams pasteSize = new LinearLayout.LayoutParams(dp(74), dp(50));
        pasteSize.leftMargin = dp(8);
        entry.addView(paste, pasteSize);
        paste.setOnClickListener(view -> {
            ClipData clip = getSystemService(ClipboardManager.class).getPrimaryClip();
            if (clip != null && clip.getItemCount() > 0) {
                link.setText(clip.getItemAt(0).coerceToText(this));
                validation = null;
                renderState();
            }
        });

        action = button("开始收听", ACCENT, 0xff241820);
        action.setMinHeight(dp(53));
        action.setOnClickListener(view -> toggle());
        add(page, action, 16);
        backToPlayer = button("返回播放器", 0xff302830, PRIMARY);
        backToPlayer.setVisibility(View.GONE);
        backToPlayer.setOnClickListener(view -> showPlayer());
        add(page, backToPlayer, 8);

        TextView trim = label("同步补偿", 15, PRIMARY);
        add(page, trim, 28);
        SeekBar slider = new SeekBar(this);
        slider.setId(View.generateViewId());
        trim.setLabelFor(slider.getId());
        slider.setMax(80);
        slider.setMinHeight(dp(48));
        slider.setProgressTintList(ColorStateList.valueOf(ACCENT));
        slider.setThumbTintList(ColorStateList.valueOf(ACCENT));
        int initial = preferences.getInt("trim", 0);
        PlaybackService.trimSeconds = initial / 1000.0;
        slider.setProgress((initial + 200) / 5);
        add(page, slider, 5);
        Button reset = button(trimText(initial), 0xff302830, PRIMARY);
        reset.setMinHeight(dp(48));
        reset.setContentDescription(trimText(initial) + "，点按重置");
        LinearLayout.LayoutParams resetSize = new LinearLayout.LayoutParams(dp(118), dp(48));
        resetSize.gravity = Gravity.CENTER_HORIZONTAL;
        page.addView(reset, resetSize);
        reset.setOnClickListener(view -> slider.setProgress(40));
        slider.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(SeekBar seek, int progress, boolean fromUser) {
                int value = (progress - 40) * 5;
                PlaybackService.trimSeconds = value / 1000.0;
                preferences.edit().putInt("trim", value).apply();
                reset.setText(trimText(value));
                reset.setContentDescription(trimText(value) + "，点按重置");
            }
            @Override public void onStartTrackingTouch(SeekBar seek) { }
            @Override public void onStopTrackingTouch(SeekBar seek) { }
        });
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(BACKGROUND);
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            applyInsets(view, insets);
            return insets;
        });
        root.addView(scroll);
        player = new LinearLayout(this);
        player.setOrientation(LinearLayout.VERTICAL);
        player.setVisibility(View.GONE);
        root.addView(player, new FrameLayout.LayoutParams(-1, -1));
        Button settings = button("连接与同步", 0xff25222c, PRIMARY);
        settings.setOnClickListener(view -> showSetup());
        player.addView(settings, new LinearLayout.LayoutParams(-1, dp(44)));
        playerContent = new FrameLayout(this);
        player.addView(playerContent, new LinearLayout.LayoutParams(-1, 0, 1));
        loading = new LinearLayout(this);
        loading.setOrientation(LinearLayout.VERTICAL);
        loading.setGravity(Gravity.CENTER);
        loading.addView(new ProgressBar(this));
        TextView loadingText = label("正在加载播放器", 15, SECONDARY);
        loadingText.setGravity(Gravity.CENTER);
        add(loading, loadingText, 12);
        playerContent.addView(loading, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);
        page.requestFocus();
        renderState();
        if (PlaybackService.active) {
            try { openPlayer(new ReceiverLink(preferences.getString("link", "")).player.toString()); }
            catch (IllegalArgumentException ignored) { }
        }
    }

    private void applyInsets(View view, WindowInsets insets) {
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars()
                    | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
            view.setPadding(bars.left, bars.top, bars.right, bars.bottom);
        }
    }

    private void toggle() {
        validation = null;
        Intent intent = new Intent(this, PlaybackService.class);
        if (PlaybackService.active || pendingStart) {
            pendingStart = false;
            startService(intent.setAction(PlaybackService.STOP));
            return;
        }
        String entered = link.getText().toString().trim();
        ReceiverLink receiverLink;
        try { receiverLink = new ReceiverLink(entered); }
        catch (IllegalArgumentException invalid) {
            validation = "请粘贴 Mac 上复制的完整收听链接";
            renderState();
            return;
        }
        preferences.edit().putString("link", entered).apply();
        getSystemService(InputMethodManager.class).hideSoftInputFromWindow(link.getWindowToken(), 0);
        link.clearFocus();
        pendingStart = true;
        commandAt = android.os.SystemClock.elapsedRealtime();
        startForegroundService(intent.setAction(PlaybackService.START).putExtra("link", entered));
        openPlayer(receiverLink.player.toString());
        renderState();
    }

    private void showSetup() {
        player.setVisibility(View.GONE);
        setup.setVisibility(View.VISIBLE);
    }

    private void showPlayer() {
        validation = null;
        setup.setVisibility(View.GONE);
        player.setVisibility(View.VISIBLE);
        if (web == null) loadPlayer();
    }

    private void openPlayer(String url) {
        if (!url.equals(roomPage)) {
            discardPlayer();
            roomPage = url;
        }
        backToPlayer.setVisibility(View.VISIBLE);
        showPlayer();
    }

    private void loadPlayer() {
        if (playerScript == null) {
            try (InputStream source = getAssets().open("NativePlayer.js")) {
                ByteArrayOutputStream contents = new ByteArrayOutputStream();
                byte[] bytes = new byte[4096];
                for (int count; (count = source.read(bytes)) != -1;) contents.write(bytes, 0, count);
                playerScript = contents.toString("UTF-8");
            } catch (IOException error) {
                showPageError();
                return;
            }
        }
        web = new WebView(this);
        web.setVisibility(View.INVISIBLE);
        loading.setVisibility(View.VISIBLE);
        web.setBackgroundColor(BACKGROUND);
        web.getSettings().setJavaScriptEnabled(true);
        web.getSettings().setDomStorageEnabled(true);
        web.getSettings().setAllowFileAccess(false);
        web.getSettings().setAllowContentAccess(false);
        web.getSettings().setMediaPlaybackRequiresUserGesture(true);
        web.setWebViewClient(new WebViewClient() {
            @Override public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                String destination = request.getUrl().toString();
                if ("lancast-native://listening".equals(destination)) {
                    if (view == web && request.isForMainFrame() && pageReady && roomPage.equals(view.getUrl())) toggle();
                    return true;
                }
                return !request.isForMainFrame() || !roomPage.equals(destination);
            }

            @Override public void onPageFinished(WebView view, String url) {
                if (view != web || pageReady) return;
                if (!roomPage.equals(url)) {
                    showPageError();
                    return;
                }
                view.evaluateJavascript(playerScript, result -> {
                    if (view != web || !roomPage.equals(view.getUrl())) return;
                    if (!"true".equals(result)) {
                        showPageError();
                        return;
                    }
                    handler.removeCallbacks(playerTimeout);
                    pageReady = true;
                    renderedState = null;
                    loading.setVisibility(View.GONE);
                    view.setVisibility(View.VISIBLE);
                    renderState();
                });
            }

            @Override public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                if (view == web && request.isForMainFrame()) showPageError();
            }

            @Override public void onReceivedHttpError(WebView view, WebResourceRequest request, WebResourceResponse response) {
                if (view == web && request.isForMainFrame()) showPageError();
            }

            @Override public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                if (view == web) showPageError();
                return true;
            }
        });
        playerContent.addView(web, new FrameLayout.LayoutParams(-1, -1));
        handler.postDelayed(playerTimeout, PLAYER_TIMEOUT_MS);
        web.loadUrl(roomPage);
    }

    private void discardPlayer() {
        handler.removeCallbacks(playerTimeout);
        pageReady = false;
        if (web != null) {
            WebView previous = web;
            web = null;
            playerContent.removeView(previous);
            previous.destroy();
        }
    }

    private void showPageError() {
        discardPlayer();
        validation = "播放器未加载，请检查 Mac 广播后重试";
        backToPlayer.setText("重新加载播放器");
        showSetup();
        renderState();
    }

    private void renderState() {
        if (PlaybackService.active || android.os.SystemClock.elapsedRealtime() - commandAt >= 1000) pendingStart = false;
        boolean listening = pendingStart || PlaybackService.active;
        String caption = validation != null ? validation : pendingStart ? "正在连接…" : PlaybackService.status;
        if (!caption.contentEquals(status.getText())) status.setText(caption);
        String command = listening ? "停止收听" : "开始收听";
        if (!command.contentEquals(action.getText())) action.setText(command);
        link.setEnabled(!listening);
        paste.setEnabled(!listening);
        paste.setAlpha(listening ? 0.5f : 1f);
        if (pageReady) {
            String next = "window.lancastNativePlayer(" + listening + "," + JSONObject.quote(caption)
                    + "," + Math.round(PlaybackService.trimSeconds * 1000) + ");";
            if (!next.equals(renderedState)) {
                renderedState = next;
                web.evaluateJavascript(next, null);
            }
        }
    }

    private void add(LinearLayout page, View view, int margin) {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.topMargin = dp(margin);
        page.addView(view, params);
    }

    private TextView label(String text, int size, int color) {
        TextView result = new TextView(this);
        result.setText(text);
        result.setTextColor(color);
        result.setTextSize(size);
        return result;
    }

    private Button button(String text, int background, int color) {
        Button result = new Button(this);
        result.setText(text);
        result.setAllCaps(false);
        result.setTextColor(color);
        result.setPadding(dp(6), 0, dp(6), 0);
        result.setBackground(new android.graphics.drawable.RippleDrawable(
                ColorStateList.valueOf(Color.argb(56, 255, 255, 255)), shape(background), null));
        return result;
    }

    private GradientDrawable shape(int color) {
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(color);
        shape.setCornerRadius(dp(8));
        return shape;
    }

    private int dp(int px) { return Math.round(px * getResources().getDisplayMetrics().density); }
    private static String trimText(int value) { return String.format(Locale.ROOT, "%+d ms", value); }

    @Override protected void onResume() { super.onResume(); handler.post(refresh); }
    @Override protected void onPause() { handler.removeCallbacks(refresh); super.onPause(); }
    @Override protected void onDestroy() {
        discardPlayer();
        super.onDestroy();
    }

    @Override public void onBackPressed() {
        if (player.getVisibility() == View.VISIBLE) showSetup();
        else super.onBackPressed();
    }
}
