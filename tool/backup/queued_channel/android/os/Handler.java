package android.os;

import java.util.concurrent.BlockingQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;

/** Host main queue used by Flutter's real PlatformTaskQueue and the test Activity. */
public final class Handler {
    private static final BlockingQueue<Runnable> MAIN = new LinkedBlockingQueue<>();

    public Handler(Looper looper) {}
    public static Handler createAsync(Looper looper) { return new Handler(looper); }
    public boolean post(Runnable task) { return MAIN.add(task); }

    public static void enqueue(Runnable task) { MAIN.add(task); }
    public static void runNext() throws InterruptedException {
        Runnable task = MAIN.poll(5, TimeUnit.SECONDS);
        if (task == null) throw new AssertionError("missing main-thread callback");
        task.run();
    }
}
