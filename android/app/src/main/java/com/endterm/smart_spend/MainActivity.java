package com.endterm.smart_spend;

import android.Manifest;
import android.content.ContentResolver;
import android.content.ContentValues;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;

import androidx.annotation.NonNull;
import androidx.core.app.ActivityCompat;
import androidx.core.content.ContextCompat;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;

public class MainActivity extends FlutterActivity {
    private static final String CHANNEL = "smart_spend/downloads";
    private static final int REQ_WRITE_LEGACY = 4001;

    private MethodChannel.Result pendingResult;
    private String pendingPath;
    private String pendingName;
    private String pendingMime;

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (!"saveToDownloads".equals(call.method)) {
                        result.notImplemented();
                        return;
                    }
                    String path = call.argument("path");
                    String name = call.argument("name");
                    String mime = call.argument("mime");
                    if (path == null || name == null) {
                        result.error("bad_args", "Thiếu path hoặc name", null);
                        return;
                    }
                    if (mime == null) mime = "application/octet-stream";

                    // Android 9 trở xuống cần quyền ghi bộ nhớ; Android 10+ dùng MediaStore, không cần quyền.
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q
                            && ContextCompat.checkSelfPermission(this, Manifest.permission.WRITE_EXTERNAL_STORAGE)
                            != PackageManager.PERMISSION_GRANTED) {
                        pendingResult = result;
                        pendingPath = path;
                        pendingName = name;
                        pendingMime = mime;
                        ActivityCompat.requestPermissions(
                                this,
                                new String[]{Manifest.permission.WRITE_EXTERNAL_STORAGE},
                                REQ_WRITE_LEGACY);
                        return;
                    }
                    save(path, name, mime, result);
                });
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, @NonNull String[] permissions, @NonNull int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode != REQ_WRITE_LEGACY || pendingResult == null) return;
        MethodChannel.Result result = pendingResult;
        String path = pendingPath, name = pendingName, mime = pendingMime;
        pendingResult = null;
        pendingPath = pendingName = pendingMime = null;
        if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            save(path, name, mime, result);
        } else {
            result.error("permission_denied", "Chưa được cấp quyền ghi vào bộ nhớ", null);
        }
    }

    private void save(String path, String name, String mime, MethodChannel.Result result) {
        try {
            File src = new File(path);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ContentResolver resolver = getContentResolver();
                ContentValues values = new ContentValues();
                values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
                values.put(MediaStore.MediaColumns.MIME_TYPE, mime);
                values.put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/SmartSpend");
                values.put(MediaStore.MediaColumns.IS_PENDING, 1);
                Uri uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
                if (uri == null) throw new Exception("Không tạo được file trong Downloads");
                try (InputStream in = new FileInputStream(src);
                     OutputStream out = resolver.openOutputStream(uri)) {
                    if (out == null) throw new Exception("Không mở được file để ghi");
                    copy(in, out);
                } catch (Exception e) {
                    resolver.delete(uri, null, null);
                    throw e;
                }
                values.clear();
                values.put(MediaStore.MediaColumns.IS_PENDING, 0);
                resolver.update(uri, values, null, null);
                result.success("Download/SmartSpend/" + displayNameOf(resolver, uri, name));
            } else {
                File dir = new File(
                        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                        "SmartSpend");
                if (!dir.exists() && !dir.mkdirs()) throw new Exception("Không tạo được thư mục Downloads/SmartSpend");
                File dest = uniqueFile(dir, name);
                try (InputStream in = new FileInputStream(src);
                     OutputStream out = new FileOutputStream(dest)) {
                    copy(in, out);
                }
                android.media.MediaScannerConnection.scanFile(this, new String[]{dest.getAbsolutePath()}, new String[]{mime}, null);
                result.success("Download/SmartSpend/" + dest.getName());
            }
        } catch (Exception e) {
            result.error("save_failed", e.getMessage(), null);
        }
    }

    private static String displayNameOf(ContentResolver resolver, Uri uri, String fallback) {
        try (android.database.Cursor c = resolver.query(
                uri, new String[]{MediaStore.MediaColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst()) return c.getString(0);
        } catch (Exception ignored) {
        }
        return fallback;
    }

    private static File uniqueFile(File dir, String name) {
        File f = new File(dir, name);
        if (!f.exists()) return f;
        int dot = name.lastIndexOf('.');
        String base = dot > 0 ? name.substring(0, dot) : name;
        String ext = dot > 0 ? name.substring(dot) : "";
        int i = 1;
        while (f.exists()) {
            f = new File(dir, base + " (" + i + ")" + ext);
            i++;
        }
        return f;
    }

    private static void copy(InputStream in, OutputStream out) throws Exception {
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
        out.flush();
    }
}
