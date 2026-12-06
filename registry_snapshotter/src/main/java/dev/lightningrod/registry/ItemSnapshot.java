package dev.lightningrod.registry;

import java.io.DataOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;

/**
 * Item facts entity physics reads: the damage type tag each item resists by default, as its
 * damage_resistant component names it, which decides what a dropped item survives.
 */
final class ItemSnapshot {
    static void write(DataOutputStream output) throws Exception {
        List<String> tags = new ArrayList<>();
        int[] resisted = new int[BuiltInRegistries.ITEM.size()];
        int at = 0;
        for (var item : BuiltInRegistries.ITEM) {
            var resistant = item.components().get(DataComponents.DAMAGE_RESISTANT);
            if (resistant != null) {
                String name = PhysicsApi.resistedTag(resistant);
                int index = tags.indexOf(name);
                if (index < 0) {
                    tags.add(name);
                    index = tags.size() - 1;
                }
                if (index > 254) throw new IllegalStateException("Too many resisted damage tags");
                resisted[at] = index + 1;
            }
            at++;
        }
        output.writeInt(tags.size());
        for (var tag : tags) {
            byte[] bytes = tag.getBytes(StandardCharsets.UTF_8);
            output.writeShort(bytes.length);
            output.write(bytes);
        }
        output.writeInt(resisted.length);
        for (int index : resisted) output.writeByte(index);
        writeAttributes(output);
    }

    /**
     * Each item's default attribute modifiers, as its attribute_modifiers component lists them, its
     * weapon component, and its blocks_attacks component. Names go in one table: attributes,
     * modifier ids, slot groups, damage type tags and sounds.
     */
    private static void writeAttributes(DataOutputStream output) throws Exception {
        List<String> names = new ArrayList<>();
        var items = new ArrayList<net.minecraft.world.item.Item>();
        for (var item : BuiltInRegistries.ITEM) items.add(item);
        for (var item : items) {
            var consumable = item.components().get(DataComponents.CONSUMABLE);
            if (consumable != null) name(names, consumable.sound().value().location().toString());
            if (consumable != null) for (var effect : consumable.onConsumeEffects())
                if (effect instanceof net.minecraft.world.item.consume_effects.PlaySoundConsumeEffect sound) name(names, sound.sound().value().location().toString());
            var cooldown = item.components().get(DataComponents.USE_COOLDOWN);
            if (cooldown != null) name(names, cooldown.cooldownGroup().map(Object::toString).orElse(""));
            var modifiers = item.components().get(DataComponents.ATTRIBUTE_MODIFIERS);
            if (modifiers == null) continue;
            for (var entry : modifiers.modifiers()) {
                name(names, entry.attribute().getRegisteredName());
                name(names, entry.modifier().id().toString());
                name(names, entry.slot().getSerializedName());
            }
            var blocks = item.components().get(DataComponents.BLOCKS_ATTACKS);
            if (blocks == null) continue;
            name(names, PhysicsApi.bypassedTag(blocks));
            name(names, blocks.blockSound().map(sound -> sound.value().location().toString()).orElse(""));
            name(names, blocks.disableSound().map(sound -> sound.value().location().toString()).orElse(""));
        }
        for (var effect : BuiltInRegistries.MOB_EFFECT) {
            var holder = BuiltInRegistries.MOB_EFFECT.wrapAsHolder(effect);
            name(names, BuiltInRegistries.MOB_EFFECT.getKey(effect).toString());
            name(names, particleOf(holder));
            effect.createModifiers(0, (attribute, modifier) -> {
                name(names, attribute.getRegisteredName());
                name(names, modifier.id().toString());
            });
        }
        output.writeInt(names.size());
        for (var value : names) {
            byte[] bytes = value.getBytes(StandardCharsets.UTF_8);
            output.writeShort(bytes.length);
            output.write(bytes);
        }
        output.writeInt(items.size());
        for (var item : items) {
            var modifiers = item.components().get(DataComponents.ATTRIBUTE_MODIFIERS);
            var entries = modifiers == null ? List.<net.minecraft.world.item.component.ItemAttributeModifiers.Entry>of() : modifiers.modifiers();
            if (entries.size() > 255) throw new IllegalStateException("Too many attribute modifiers on an item");
            output.writeByte(entries.size());
            for (var entry : entries) {
                output.writeShort(names.indexOf(entry.attribute().getRegisteredName()));
                output.writeShort(names.indexOf(entry.modifier().id().toString()));
                output.writeShort(names.indexOf(entry.slot().getSerializedName()));
                output.writeByte(entry.modifier().operation().id());
                output.writeDouble(entry.modifier().amount());
            }
            var weapon = item.components().get(DataComponents.WEAPON);
            output.writeByte(weapon == null ? 0 : 1);
            if (weapon != null) {
                if (weapon.itemDamagePerAttack() < 0 || weapon.itemDamagePerAttack() > 65535) throw new IllegalStateException("Weapon wear out of range");
                output.writeShort(weapon.itemDamagePerAttack());
                output.writeFloat(weapon.disableBlockingForSeconds());
            }
            writeBlocking(output, names, item.components().get(DataComponents.BLOCKS_ATTACKS));
            writeConsumable(output, names, item);
        }
        writeListeners(output, items);
        writeEffects(output, names);
        writePotions(output);
    }

    /**
     * What eating or drinking an item does by default: its consumable, food, use_remainder and
     * use_cooldown components, a flag byte saying which follow. Consume effects are only counted,
     * as the server has no status effects yet.
     */
    private static void writeConsumable(DataOutputStream output, List<String> names, net.minecraft.world.item.Item item) throws Exception {
        var consumable = item.components().get(DataComponents.CONSUMABLE);
        var food = item.components().get(DataComponents.FOOD);
        var remainder = item.components().get(DataComponents.USE_REMAINDER);
        var cooldown = item.components().get(DataComponents.USE_COOLDOWN);
        output.writeByte((consumable != null ? 1 : 0) | (food != null ? 2 : 0) | (remainder != null ? 4 : 0) | (cooldown != null ? 8 : 0));
        if (consumable != null) {
            output.writeFloat(consumable.consumeSeconds());
            var animation = consumable.animation().getSerializedName();
            output.writeByte(animation.equals("eat") ? 0 : animation.equals("drink") ? 1 : 2);
            output.writeShort(names.indexOf(consumable.sound().value().location().toString()));
            output.writeByte(consumable.hasConsumeParticles() ? 1 : 0);
            if (consumable.onConsumeEffects().size() > 255) throw new IllegalStateException("Too many consume effects");
            output.writeByte(consumable.onConsumeEffects().size());
            for (var effect : consumable.onConsumeEffects()) writeConsumeEffect(output, names, effect);
        }
        if (food != null) {
            if (food.nutrition() < 0 || food.nutrition() > 255) throw new IllegalStateException("Nutrition out of range");
            output.writeByte(food.nutrition());
            output.writeFloat(food.saturation());
            output.writeByte(food.canAlwaysEat() ? 1 : 0);
        }
        if (remainder != null) output.writeInt(BuiltInRegistries.ITEM.getId(PhysicsApi.remainderItem(remainder)));
        if (cooldown != null) {
            output.writeFloat(cooldown.seconds());
            output.writeShort(names.indexOf(cooldown.cooldownGroup().map(Object::toString).orElse("")));
        }
    }

    /**
     * One consume effect: a type byte, then its fields. Applying effects names them with a chance,
     * removing names the effects taken away, a random teleport its reach, a sound its name.
     */
    private static void writeConsumeEffect(DataOutputStream output, List<String> names, net.minecraft.world.item.consume_effects.ConsumeEffect effect) throws Exception {
        if (effect instanceof net.minecraft.world.item.consume_effects.ApplyStatusEffectsConsumeEffect apply) {
            output.writeByte(0);
            output.writeFloat(apply.probability());
            writeInstances(output, apply.effects());
        } else if (effect instanceof net.minecraft.world.item.consume_effects.RemoveStatusEffectsConsumeEffect remove) {
            output.writeByte(1);
            var removed = new ArrayList<net.minecraft.world.effect.MobEffect>();
            for (var holder : remove.effects()) removed.add(holder.value());
            if (removed.size() > 255) throw new IllegalStateException("Too many removed effects");
            output.writeByte(removed.size());
            for (var value : removed) output.writeByte(effectId(value));
        } else if (effect instanceof net.minecraft.world.item.consume_effects.ClearAllStatusEffectsConsumeEffect) {
            output.writeByte(2);
        } else if (effect instanceof net.minecraft.world.item.consume_effects.TeleportRandomlyConsumeEffect teleport) {
            output.writeByte(3);
            output.writeFloat(teleport.diameter());
        } else if (effect instanceof net.minecraft.world.item.consume_effects.PlaySoundConsumeEffect sound) {
            output.writeByte(4);
            output.writeShort(names.indexOf(sound.sound().value().location().toString()));
        } else {
            throw new IllegalStateException("Unsupported consume effect " + effect.getClass().getName());
        }
    }

    /** Effect instances: the effect, amplifier, duration and ambient, visible and icon flags. */
    private static void writeInstances(DataOutputStream output, List<net.minecraft.world.effect.MobEffectInstance> instances) throws Exception {
        if (instances.size() > 255) throw new IllegalStateException("Too many effect instances");
        output.writeByte(instances.size());
        for (var instance : instances) {
            if (instance.getAmplifier() < 0 || instance.getAmplifier() > 255) throw new IllegalStateException("Amplifier out of range");
            output.writeByte(effectId(instance.getEffect().value()));
            output.writeByte(instance.getAmplifier());
            output.writeInt(instance.getDuration());
            output.writeByte((instance.isAmbient() ? 1 : 0) | (instance.isVisible() ? 2 : 0) | (instance.showIcon() ? 4 : 0));
        }
    }

    private static int effectId(net.minecraft.world.effect.MobEffect effect) {
        int id = BuiltInRegistries.MOB_EFFECT.getId(effect);
        if (id < 0 || id > 255) throw new IllegalStateException("Effect id out of range");
        return id;
    }

    private static String particleOf(net.minecraft.core.Holder<net.minecraft.world.effect.MobEffect> effect) {
        var particle = effect.value().createParticleOptions(new net.minecraft.world.effect.MobEffectInstance(effect));
        return BuiltInRegistries.PARTICLE_TYPE.getKey(particle.getType()).toString();
    }

    /**
     * What else an item does as it is consumed, by its default components: a flag byte saying
     * whether it holds potion contents (with its default potion, or -1), suspicious stew effects
     * (with the effects) and an ominous bottle amplifier (with the amplifier).
     */
    private static void writeListeners(DataOutputStream output, List<net.minecraft.world.item.Item> items) throws Exception {
        for (var item : items) {
            var potion = item.components().get(DataComponents.POTION_CONTENTS);
            var stew = item.components().get(DataComponents.SUSPICIOUS_STEW_EFFECTS);
            var ominous = item.components().get(DataComponents.OMINOUS_BOTTLE_AMPLIFIER);
            output.writeByte((potion != null ? 1 : 0) | (stew != null ? 2 : 0) | (ominous != null ? 4 : 0));
            if (potion != null) output.writeShort(potion.potion().map(holder -> BuiltInRegistries.POTION.getId(holder.value())).orElse(-1));
            if (stew != null) {
                var instances = new ArrayList<net.minecraft.world.effect.MobEffectInstance>();
                for (var entry : stew.effects()) instances.add(entry.createEffectInstance());
                writeInstances(output, instances);
            }
            if (ominous != null) output.writeByte(ominous.value());
        }
    }

    /**
     * Every effect by its registry id: its name, category, color, whether it is instantaneous,
     * its particle, and its attribute modifiers at amplifier 0, which scale by amplifier plus one.
     */
    private static void writeEffects(DataOutputStream output, List<String> names) throws Exception {
        output.writeInt(BuiltInRegistries.MOB_EFFECT.size());
        for (var effect : BuiltInRegistries.MOB_EFFECT) {
            var holder = BuiltInRegistries.MOB_EFFECT.wrapAsHolder(effect);
            output.writeShort(names.indexOf(BuiltInRegistries.MOB_EFFECT.getKey(effect).toString()));
            output.writeByte(effect.getCategory().ordinal());
            output.writeInt(effect.getColor());
            output.writeByte(PhysicsApi.instantaneous(effect) ? 1 : 0);
            output.writeShort(names.indexOf(particleOf(holder)));
            var modifiers = new ArrayList<Object[]>();
            effect.createModifiers(0, (attribute, modifier) -> modifiers.add(new Object[] { attribute.getRegisteredName(), modifier }));
            output.writeByte(modifiers.size());
            for (var entry : modifiers) {
                var modifier = (net.minecraft.world.entity.ai.attributes.AttributeModifier) entry[1];
                output.writeShort(names.indexOf((String) entry[0]));
                output.writeShort(names.indexOf(modifier.id().toString()));
                output.writeByte(modifier.operation().id());
                output.writeDouble(modifier.amount());
            }
        }
    }

    /** Every potion by its registry id: the effects drinking it gives. */
    private static void writePotions(DataOutputStream output) throws Exception {
        output.writeInt(BuiltInRegistries.POTION.size());
        for (var potion : BuiltInRegistries.POTION) writeInstances(output, potion.getEffects());
    }

    /**
     * A blocks_attacks component: how long a raised item takes to block, what it takes off each
     * hit by angle, how it wears, and what passes it. A reduction limited to some damage types is
     * marked so, since no vanilla item limits one.
     */
    private static void writeBlocking(DataOutputStream output, List<String> names, net.minecraft.world.item.component.BlocksAttacks blocks) throws Exception {
        output.writeByte(blocks == null ? 0 : 1);
        if (blocks == null) return;
        output.writeFloat(blocks.blockDelaySeconds());
        output.writeFloat(blocks.disableCooldownScale());
        var reductions = blocks.damageReductions();
        if (reductions.size() > 255) throw new IllegalStateException("Too many damage reductions");
        output.writeByte(reductions.size());
        for (var reduction : reductions) {
            output.writeFloat(reduction.horizontalBlockingAngle());
            output.writeByte(reduction.type().isPresent() ? 1 : 0);
            output.writeFloat(reduction.base());
            output.writeFloat(reduction.factor());
        }
        output.writeFloat(blocks.itemDamage().threshold());
        output.writeFloat(blocks.itemDamage().base());
        output.writeFloat(blocks.itemDamage().factor());
        output.writeShort(names.indexOf(PhysicsApi.bypassedTag(blocks)));
        output.writeShort(names.indexOf(blocks.blockSound().map(sound -> sound.value().location().toString()).orElse("")));
        output.writeShort(names.indexOf(blocks.disableSound().map(sound -> sound.value().location().toString()).orElse("")));
    }

    private static void name(List<String> names, String value) {
        if (!names.contains(value)) names.add(value);
        if (names.size() > 65535) throw new IllegalStateException("Too many attribute names");
    }
}
