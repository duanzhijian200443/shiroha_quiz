package io.flutter.embedding.engine.dart;

import android.app.Activity;
import android.os.Handler;
import com.example.shiroha_quiz.backup.BackupExportChannel;
import io.flutter.embedding.engine.FlutterJNI;
import io.flutter.embedding.engine.FlutterJNI.Answer;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.UUID;

public final class QueuedReserveFixture {
    private static final String CHANNEL = "shiroha/backup_directory_export";
    private static final String PROFILE = "development";

    private static final class Host {
        final FlutterJNI jni = new FlutterJNI();
        final DartMessenger messenger = new DartMessenger(jni, options -> Runnable::run);
        final Activity activity;
        final BackupExportChannel channel;
        int lastReply;

        Host(Path root) {
            activity = new Activity(root.toFile());
            channel = register();
        }

        BackupExportChannel register() {
            return new BackupExportChannel(activity, new MethodChannel(messenger, CHANNEL), new HashSet<>());
        }

        int send(String method, String token) {
            MethodCall call = new MethodCall(method, Map.of("token", token, "profile", PROFILE));
            ByteBuffer message = StandardMethodCodec.INSTANCE.encodeMethodCall(call);
            messenger.handleMessageFromDart(CHANNEL, message.flip(), ++lastReply, 0);
            return lastReply;
        }

        Answer await(int id) throws InterruptedException {
            while (!jni.attempts.containsKey(id)) Handler.runNext();
            return jni.attempts.get(id);
        }

        Answer call(String method, String token) throws InterruptedException {
            return await(send(method, token));
        }

        void detach() {
            channel.dispose();
            jni.detached = true;
        }
    }

    private static void require(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }

    private static String token() { return UUID.randomUUID().toString(); }

    private static void rejected(Answer reply, String code, Object details) {
        require(code.equals(reply.error()) && Objects.equals(details, reply.details()), "wrong rejection");
    }

    private static Map<String, String> notAdmitted(String token) {
        return Map.of("token", token, "profile", PROFILE, "reserve", "notAdmitted");
    }

    private static void fresh(Host host, String token) throws InterruptedException {
        Answer reply = host.call("reserve", token);
        require(reply.delivered() && reply.error() == null && reply.value() instanceof Map<?, ?> value
            && Boolean.FALSE.equals(value.get("exists")) && "generated".equals(value.get("state")),
            "fresh reservation must succeed");
    }

    private static void drained(Answer reply, String token) {
        require(reply.error() == null
            && Map.of("token", token, "profile", PROFILE, "drained", true).equals(reply.value()),
            "original owner must drain");
    }

    private static void capturedBeforeRetirement(Path root) throws InterruptedException {
        Host old = new Host(root);
        String stale = token();
        Handler.enqueue(old::detach);
        // DartMessenger captures HandlerInfo now. PlatformTaskQueue posts both
        // method calls behind the already queued Activity teardown.
        int reserve = old.send("reserve", stale);
        int status = old.send("status", stale);
        Handler.runNext();
        require(old.jni.detached && old.jni.attempts.isEmpty(), "teardown must precede dispatch");

        Host current = new Host(root);
        Answer late = old.await(reserve);
        rejected(late, "canceled", notAdmitted(stale));
        require(!late.delivered(), "old engine must miss its reply");
        rejected(old.await(status), "canceled", null);
        require(old.activity.privateDirectoryReads.get() == 0, "retired handler touched private storage");
        require(List.of().equals(current.call("status", token()).value()), "expected empty profile");

        // The new engine never learns or closes the retired token.
        String owned = token();
        fresh(current, owned);
        Host retiring = new Host(root);
        Handler.enqueue(retiring::detach);
        int staleClose = retiring.send("close", owned);
        rejected(retiring.await(staleClose), "canceled", null);
        String contender = token();
        rejected(current.call("reserve", contender), "busy", notAdmitted(contender));
        drained(current.call("close", owned), owned);
        String next = token();
        fresh(current, next);
        drained(current.call("close", next), next);
        current.detach();
    }

    private static void admittedBeforeRetirement(Path root) throws InterruptedException {
        Host old = new Host(root);
        Host replacement = new Host(root);
        String original = token();
        fresh(old, original);
        Handler.enqueue(old::detach);
        int duplicate = old.send("reserve", original);
        int capturedClose = old.send("close", original);
        int rejoin = replacement.send("close", original);
        // The original owner is already registered. A duplicate cannot
        // certify non-admission. Both exact closes join the actual serial drain.
        rejected(old.await(duplicate), "busy", null);
        drained(old.await(capturedClose), original);
        drained(replacement.await(rejoin), original);
        drained(replacement.call("close", original), original);
        String next = token();
        fresh(replacement, next);
        drained(replacement.call("close", next), next);
        replacement.detach();
    }

    private static void repeatedDispose(Path root) throws InterruptedException {
        Host host = new Host(root);
        host.channel.dispose();
        BackupExportChannel replacement = host.register();
        host.channel.dispose();
        String next = token();
        fresh(host, next);
        drained(host.call("close", next), next);
        replacement.dispose();
    }

    public static void main(String[] args) throws Exception {
        Path root = Files.createTempDirectory(Path.of(args[0]), "empty-profile-");
        Path store = root.resolve("shiroha-b0-export-v1");
        Path profile = Files.createDirectories(store.resolve(PROFILE));
        try {
            capturedBeforeRetirement(root);
            admittedBeforeRetirement(root);
            repeatedDispose(root);
        } finally {
            // This fixture never generates an archive or exchanges user data.
            Files.delete(profile);
            Files.delete(store);
            Files.delete(root);
        }
        System.out.println("PASS queued Flutter dispatch, retired admission, original drains and replacement owner");
    }
}
