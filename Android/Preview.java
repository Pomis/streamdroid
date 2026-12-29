package dev.pomisoft.streamdroid;

import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.ImageDecoder;
import android.media.MediaDataSource;
import android.media.MediaMetadataRetriever;
import android.media.ThumbnailUtils;
import android.os.Build;
import android.provider.MediaStore;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;

// One connection per Files window. Each request is a video flag followed
// by a length-prefixed UTF-8 path. Replies are length-prefixed JPEGs,
// with zero length for an unreadable or unsupported file.
public final class Preview {
    private static final int SIDE = 400;

    public static void main(String[] args) throws IOException {
        new File(args[0]).delete();
        DataInputStream input = new DataInputStream(System.in);
        DataOutputStream output = new DataOutputStream(System.out);
        ByteArrayOutputStream jpeg = new ByteArrayOutputStream();
        while (true) {
            int kind = input.read();
            if (kind < 0) return;
            int length = input.readInt();
            if (length <= 0 || length > 4096) return;
            byte[] path = new byte[length];
            input.readFully(path);
            jpeg.reset();
            try {
                String filename = new String(path, StandardCharsets.UTF_8);
                Bitmap bitmap = kind == 1 ? videoFrame(filename) : decode(filename);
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

    @SuppressWarnings("deprecation")
    private static Bitmap videoFrame(String path) throws IOException {
        if (Build.VERSION.SDK_INT < 27) {
            return ThumbnailUtils.createVideoThumbnail(path, MediaStore.Video.Thumbnails.MINI_KIND);
        }
        MediaMetadataRetriever video = new MediaMetadataRetriever();
        // The path and descriptor overloads can require an application
        // context, which app_process does not have. Read only requested ranges.
        try (RandomAccessFile file = new RandomAccessFile(path, "r")) {
            video.setDataSource(new MediaDataSource() {
                @Override public synchronized int readAt(long position, byte[] buffer,
                        int offset, int size) throws IOException {
                    file.seek(position);
                    return file.read(buffer, offset, size);
                }

                @Override public long getSize() throws IOException { return file.length(); }
                @Override public void close() throws IOException { file.close(); }
            });
            // A negative time asks Android to choose a representative frame.
            return video.getScaledFrameAtTime(-1, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, SIDE, SIDE);
        } finally {
            video.release();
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
