package dev.lightningrod.e2e;

import java.nio.file.Files;
import java.nio.file.Path;
import net.minecraft.client.Minecraft;

public final class FixtureApiTest {
    public static void main(String[] args) throws Exception {
        lateChatFailure(false);
        lateChatFailure(true);
    }

    // A fixture may check a message before it records it, or record it first and count copies.
    private static void lateChatFailure(boolean recordFirst) throws Exception {
        Path directory = Files.createTempDirectory("e2e-late-chat-");
        Recorder recorder = new Recorder();
        recorder.artifacts = directory;
        recorder.enabled = true;
        recorder.expectedPeers = java.util.List.of("alice", "bob");
        recorder.peer = "alice";
        recorder.fixture = new Fixture(recorder) {
            @Override void tick(Minecraft game, int loaded, int missing) {}
            @Override void chat(String text) {
                if (!recordFirst && r.receivedChat.contains(text)) client.fail("chat_duplicate");
                super.chat(text);
                if (recordFirst && r.receivedChat.stream().filter(text::equals).count() > 1) client.fail("chat_duplicate");
            }
        };
        try (var events = Files.newBufferedWriter(directory.resolve("events.jsonl"))) {
            recorder.events = events;
            String message = "<alice> e2e-chat:alice:short";
            recorder.chatReceived(message);
            recorder.pass("chat_complete");
            Recorder.Capture success = recorder.pendingScreenshots.getFirst();
            recorder.chatReceived(message);
            require(!recorder.resultPassed && !recorder.functionalPassed,
                "a duplicate before publication must overturn pending success");
            recorder.captureFinished(success, true);
            require(!recorder.resultPublished, "a superseded capture must not publish");
            recorder.captureFinished(recorder.pendingScreenshots.getFirst(), true);
            require(Files.readString(directory.resolve("alice.result")).equals("FAIL chat_duplicate\n"),
                "late assertion failure must be published");
        } finally {
            try (var files = Files.list(directory)) {
                for (Path file : files.toList()) Files.delete(file);
            }
            Files.delete(directory);
        }
    }

    private static void require(boolean condition, String message) {
        if (!condition) throw new AssertionError(message);
    }
}
