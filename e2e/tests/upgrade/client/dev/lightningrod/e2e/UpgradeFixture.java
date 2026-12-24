package dev.lightningrod.e2e;

import java.util.UUID;
import net.minecraft.client.Minecraft;
import net.minecraft.network.protocol.game.ServerboundMovePlayerPacket;

final class UpgradeFixture extends Fixture {
    private enum Phase { BEFORE, WAITING, RESUMED, REJECTED, RETRYING, REFUSED, COMPLETE }
    private final boolean newcomer;
    private Phase phase = Phase.BEFORE;
    private boolean positioned;
    private UUID identity;
    private UUID otherIdentity;
    private net.minecraft.network.Connection connection;

    UpgradeFixture(Recorder recorder) {
        super(recorder);
        newcomer = r.peer.equals("newcomer");
    }

    @Override boolean encrypted() { return true; }

    @Override void disconnected(Minecraft game, String title) {
        if (!newcomer || phase != Phase.BEFORE || r.joins != 0) {
            client.fail("unexpected_disconnect_during_upgrade");
            return;
        }
        phase = Phase.REJECTED;
        client.event("new_protocol_rejected", "title", title);
    }

    @Override void poll(Minecraft game) {
        if (phase == Phase.COMPLETE && client.hasMarker("upgrade.refused")) complete();
        if (phase != Phase.REJECTED) return;
        if (!client.screenshot("new_protocol_rejected").done()) return;
        if (!client.hasMarker(r.peer + ".upgrade-rejected")) client.marker(r.peer + ".upgrade-rejected");
        if (client.hasMarker("upgrade.refused")) {
            client.marker(r.peer + ".upgrade-verified");
            phase = Phase.COMPLETE;
            return;
        }
        if (!client.hasMarker("upgrade.retry")) return;
        phase = Phase.RETRYING;
        client.reconnect();
    }

    @Override void chat(String text) {
        super.chat(text);
        if (text.startsWith("Reload rejected") && client.hasMarker("upgrade.refusal-expected")) return;
        if (text.startsWith("Reload rejected") || text.startsWith("Reload failed")) client.fail("upgrade_failed: " + text);
    }

    private void complete() {
        for (String peer : r.expectedPeers) if (!client.hasMarker(peer + ".upgrade-verified")) return;
        client.pass(client.hasMarker("upgrade.refused") ? "refused_upgrade_left_everyone_playing"
            : newcomer ? "new_protocol_rejected_before_upgrade_and_admitted_after"
            : "existing_encrypted_connection_survived_protocol_upgrade");
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (phase == Phase.COMPLETE) {
            complete();
            return;
        }
        if (newcomer && phase != Phase.RETRYING) {
            client.fail("new_protocol_accepted_before_upgrade");
            return;
        }
        if (GuiApi.screen(game) != null || missingChunks(game, 2) != 0 || !game.player.onGround()) return;
        if (newcomer) {
            if (r.joins != 1) { client.fail("new_protocol_rejoined_unexpectedly"); return; }
            if (!allPlayersPresent(game, 3)) return;
            if (!client.screenshot("new_protocol_admitted").done()) return;
            client.marker(r.peer + ".upgrade-joined");
            client.marker(r.peer + ".upgrade-verified");
            phase = Phase.COMPLETE;
            return;
        }

        String otherName = r.peer.equals("alice") ? "bob" : "alice";
        double expectedX = r.peer.equals("alice") ? -3.5 : 3.5;
        double otherX = -expectedX;
        var other = game.level.players().stream().filter(player -> player.getName().getString().equals(otherName)).findFirst().orElse(null);
        if (other == null) return;
        if (phase == Phase.BEFORE) {
            if (r.joins != 1) { client.fail("upgrade_started_before_old_world_observed"); return; }
            if (!positioned) {
                identity = game.player.getUUID();
                otherIdentity = other.getUUID();
                connection = game.getConnection().getConnection();
                // The server puts back a move of 10 blocks or more in one packet, as vanilla does,
                // and spawns are spread, so the way to the mark goes 8 blocks a tick at most.
                double dx = expectedX - game.player.getX();
                double dz = 3.5 - game.player.getZ();
                double share = Math.min(1, 8 / Math.max(Math.sqrt(dx * dx + dz * dz), 8));
                double x = game.player.getX() + dx * share;
                double z = game.player.getZ() + dz * share;
                game.player.setPos(x, 65, z);
                game.player.setYRot(r.peer.equals("alice") ? -90 : 90);
                game.player.setXRot(0);
                game.getConnection().send(new ServerboundMovePlayerPacket.PosRot(x, 65, z, game.player.getYRot(), 0, true, false));
                if (share < 1) return;
                game.getConnection().sendChat("upgrade-ready-" + r.peer);
                positioned = true;
            }
            if (!r.receivedChat.contains("<" + otherName + "> upgrade-ready-" + otherName)
                || !close(other.getX(), otherX, 0.01) || !close(other.getZ(), 3.5, 0.01)) return;
            if (!allPlayersPresent(game, 2)) return;
            if (!client.screenshot("before_upgrade").done()) return;
            client.marker(r.peer + ".upgrade-before");
            phase = Phase.WAITING;
        }
        if (phase == Phase.WAITING && client.hasMarker("upgrade.refused")) {
            game.getConnection().sendChat("still-playing-" + r.peer);
            phase = Phase.REFUSED;
        }
        if (phase == Phase.REFUSED) {
            if (r.joins != 1 || game.getConnection().getConnection() != connection) {
                client.fail("refused_upgrade_replaced_connection");
                return;
            }
            if (!r.receivedChat.contains("<" + otherName + "> still-playing-" + otherName) || !allPlayersPresent(game, 2)) return;
            client.marker(r.peer + ".upgrade-verified");
            phase = Phase.COMPLETE;
            return;
        }
        if (phase == Phase.WAITING) {
            if (r.joins == 1) return;
            if (r.joins != 2) { client.fail("existing_connection_rejoined_unexpectedly"); return; }
            if (game.getConnection().getConnection() != connection) {
                client.fail("upgrade_replaced_existing_connection");
                return;
            }
            if (!game.player.getUUID().equals(identity) || !other.getUUID().equals(otherIdentity)) {
                client.fail("upgrade_changed_player_identity");
                return;
            }
            if (!close(game.player.getX(), expectedX, 0.01) || !close(game.player.getZ(), 3.5, 0.01)
                || !close(other.getX(), otherX, 0.01) || !close(other.getZ(), 3.5, 0.01)) return;
            if (!allPlayersPresent(game, 2)) return;
            if (!client.screenshot("after_upgrade").done()) return;
            client.marker(r.peer + ".upgrade-after");
            phase = Phase.RESUMED;
        }
        if (phase == Phase.RESUMED && client.hasMarker("newcomer.upgrade-joined")) {
            if (r.joins != 2) { client.fail("existing_connection_rejoined_unexpectedly"); return; }
            if (!allPlayersPresent(game, 3)) return;
            if (!client.screenshot("all_players_after_upgrade").done()) return;
            client.marker(r.peer + ".upgrade-verified");
            phase = Phase.COMPLETE;
        }
    }

    private boolean allPlayersPresent(Minecraft game, int expected) {
        if (game.level.players().size() != expected || game.getConnection().getOnlinePlayers().size() != expected) return false;
        for (String name : r.expectedPeers) {
            if (expected == 2 && name.equals("newcomer")) continue;
            if (game.level.players().stream().noneMatch(player -> player.getName().getString().equals(name))) return false;
        }
        return true;
    }
}
