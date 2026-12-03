package io.flutter.embedding.engine;

import io.flutter.plugin.common.FlutterException;
import io.flutter.plugin.common.StandardMethodCodec;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;

/** Only the native reply boundary is replaced. Detached replies stay test observations. */
public final class FlutterJNI {
    public record Answer(Object value, String error, Object details, boolean delivered) {}
    public final Map<Integer, Answer> attempts = new HashMap<>();
    public boolean detached;

    public void cleanupMessageData(long id) {}

    public void invokePlatformMessageEmptyResponseCallback(int id) {
        record(id, new Answer(null, "notImplemented", null, !detached));
    }

    public void invokePlatformMessageResponseCallback(int id, ByteBuffer buffer, int length) {
        ByteBuffer reply = buffer.duplicate().flip();
        try {
            record(id, new Answer(StandardMethodCodec.INSTANCE.decodeEnvelope(reply), null, null, !detached));
        } catch (FlutterException error) {
            record(id, new Answer(null, error.code, error.details, !detached));
        }
    }

    private void record(int id, Answer reply) {
        if (attempts.putIfAbsent(id, reply) != null) throw new AssertionError("duplicate reply");
    }
}
