package dev.pomisoft.streamdroid;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageDecoder;
import android.os.Build;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

// Runs as the adb shell for one Files window. Requests and replies are
// length-prefixed UTF-8 paths and JPEGs. Zero length means no preview.
public final class Preview {
    private static final int SIDE = 400;

    public static void main(String[] args) throws IOException {
        new File(args[0]).delete();
        DataInputStream input = new DataInputStream(System.in);
        DataOutputStream output = new DataOutputStream(System.out);
        ByteArrayOutputStream jpeg = new ByteArrayOutputStream();
        while (true) {
            int length = input.readInt();
            if (length <= 0 || length > 4096) return;
            byte[] path = new byte[length];
            input.readFully(path);
            jpeg.reset();
            try {
                Bitmap bitmap = decode(new String(path, StandardCharsets.UTF_8));
                if (bitmap != null) {
                    if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 85, jpeg)) jpeg.reset();
                    bitmap.recycle();
                }
            } catch (IOException | RuntimeException ignored) {
                jpeg.reset(); // The file may have moved or be unreadable.
            }
            output.writeInt(jpeg.size());
            jpeg.writeTo(output);
            output.flush();
        }
    }

    private static Bitmap decode(String path) throws IOException {
        if (Build.VERSION.SDK_INT >= 28) {
            return ImageDecoder.decodeBitmap(ImageDecoder.createSource(new File(path)), (decoder, info, source) -> {
                int w = info.getSize().getWidth(), h = info.getSize().getHeight();
                double scale = Math.min(1.0, (double) SIDE / Math.max(w, h));
                decoder.setAllocator(ImageDecoder.ALLOCATOR_SOFTWARE);
                decoder.setTargetSize(Math.max(1, (int) (w * scale)), Math.max(1, (int) (h * scale)));
            });
        }
        BitmapFactory.Options options = new BitmapFactory.Options();
        options.inJustDecodeBounds = true;
        BitmapFactory.decodeFile(path, options);
        options.inJustDecodeBounds = false;
        int longest = Math.max(options.outWidth, options.outHeight);
        options.inSampleSize = 1;
        while (longest / options.inSampleSize > SIDE) options.inSampleSize *= 2;
        return BitmapFactory.decodeFile(path, options);
    }
}
