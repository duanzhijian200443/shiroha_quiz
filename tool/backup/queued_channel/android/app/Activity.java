package android.app;

import android.os.Handler;
import java.io.File;
import java.util.concurrent.atomic.AtomicInteger;

public final class Activity {
    private final File root;
    public final AtomicInteger privateDirectoryReads = new AtomicInteger();

    public Activity(File root) { this.root = root; }

    public File getNoBackupFilesDir() {
        privateDirectoryReads.incrementAndGet();
        return root;
    }

    public void runOnUiThread(Runnable task) { Handler.enqueue(task); }
}
