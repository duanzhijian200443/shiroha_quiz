package androidx.tracing;

public final class Trace {
    public static void beginSection(String name) {}
    public static void endSection() {}
    public static void beginAsyncSection(String name, int id) {}
    public static void endAsyncSection(String name, int id) {}
}
