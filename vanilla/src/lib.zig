//! Vanilla gameplay as plugins on the engine, and the default server that composes them with
//! the engine's own plugins.
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const random_ticks = @import("random_ticks").random_ticks;
const sessions = @import("sessions");
const records = @import("records");
const commands = @import("commands");
const Chunks = @import("chunks").Chunks;
pub const Entities = @import("entities").Entities;
pub const EntityColumns = @import("domains").entity_columns.EntityColumns;
pub const EntityTicks = @import("entities").EntityTicks;
const Inventories = @import("inventories").Inventories;
const Worlds = @import("worlds").Worlds;
const Reload = @import("reload").Reload;
const Packets = @import("minecraft_packets").Packets;
const Input = @import("players").input.Input;
const Players = @import("players").players.Players;
pub const Markers = @import("players").markers.Markers;
const MarkersEnd = @import("players").markers.MarkersEnd;
pub const PlayerTicks = @import("players").player_ticks.PlayerTicks;
const ConnectionTicks = @import("players").player_ticks.ConnectionTicks;
pub const Domains = @import("domains").domains.Domains;
pub const WorldBlocks = @import("world_blocks").WorldBlocks;
pub const BlockEdit = @import("world_blocks").Edit;
const game_data = @import("game_data");
pub const Ticks = @import("ticks").ticks.Ticks;
pub const RandomTicks = @import("random_ticks").random_ticks.RandomTicks;
const PayloadChannels = @import("connection").payload_channels;
const Visibility = @import("replication").visibility.Visibility;
pub const Replication = @import("replication").replication.Replication;
pub const Tracking = @import("replication").tracking.Tracking;
pub const TrackingPass = @import("replication").tracking.TrackingPass;
pub const EntitySyncs = @import("replication").entity_sync.EntitySyncs;
pub const EntitySyncPass = @import("replication").entity_sync.EntitySyncPass;
const Bossbars = @import("bossbars").bossbars.Bossbars;
const Chat = @import("chat").chat.Chat;
const PlayerChat = @import("chat").player_chat.PlayerChat;
const Operators = commands.operators.Operators;
const ReloadCommands = commands.reload_commands.ReloadCommands;
const CommandDispatch = commands.dispatch.CommandDispatch;
const ChatCommands = commands.chat_commands.ChatCommands;
const Lighting = @import("terrain").lighting.Lighting;
const Streaming = @import("terrain").streaming.Streaming;
const BlockSynchronization = @import("terrain").block_sync.BlockSynchronization;
pub const TerrainTickEnd = @import("terrain").terrain.TickEnd;
pub const BlockChanges = @import("terrain").block_changes.BlockChanges;
const RecordWorkspaces = records.Workspaces;

pub const smelting = @import("vanilla_crafting").smelting;
pub const enchantment_effects = @import("vanilla_items").enchantment_effects;
pub const fuel = @import("vanilla_crafting").fuel;
pub const Datapacks = @import("vanilla_definitions").datapacks.Datapacks;
pub const tags = @import("vanilla_content").content_tags;
pub const recipes = @import("vanilla_crafting").recipes;
pub const loot = @import("vanilla_items").loot;
pub const crafting = @import("vanilla_crafting").crafting;
pub const custom_data = @import("vanilla_content").custom_data;
pub const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
pub const Spawn = @import("vanilla_world").spawn.Spawn;
pub const Time = @import("vanilla_world").time.Time;
pub const TimeCommands = @import("vanilla_world").time_commands.TimeCommands;
pub const WeatherCommands = @import("vanilla_world").weather_commands.WeatherCommands;
pub const LevelRandom = @import("vanilla_world").level_random.LevelRandom;
pub const Weather = @import("vanilla_world").weather.Weather;
pub const world_border = @import("vanilla_world").world_border;
pub const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
pub const WorldBorderCommands = @import("vanilla_world").world_border_commands.WorldBorderCommands;
pub const Environment = @import("vanilla_world").environment.Environment;
pub const VanillaWorlds = @import("vanilla_world").default_worlds.VanillaWorlds;
pub const TeleportCommands = @import("vanilla_world").teleport_commands.TeleportCommands;
pub const GamemodeCommands = @import("vanilla_player").gamemode_commands.GamemodeCommands;
pub const JoinLeaveMessages = @import("vanilla_player").join_leave_messages.JoinLeaveMessages;
pub const FallDamage = @import("vanilla_survival").fall_damage.FallDamage;
pub const PlayerBlocks = @import("vanilla_survival").player_blocks.PlayerBlocks;
pub const ItemCooldowns = @import("vanilla_items").item_cooldowns.ItemCooldowns;
pub const ItemUsing = @import("vanilla_items").item_using.ItemUsing;
pub const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
pub const Hunger = @import("vanilla_survival").hunger.Hunger;
pub const Eating = @import("vanilla_survival").eating.Eating;
pub const PlayerDeath = @import("vanilla_survival").player_death.PlayerDeath;
pub const StatusEffects = @import("vanilla_survival").status_effects.StatusEffects;
pub const EffectCommands = @import("vanilla_survival").effect_commands.EffectCommands;
pub const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
pub const BlockBehaviours = @import("vanilla_blocks").block_behaviours.BlockBehaviours;
pub const Hits = @import("vanilla_bodies").hits.Hits;
pub const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
pub const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
pub const definitions = @import("vanilla_definitions").defaults.definitions;
pub const prepareDefinitions = @import("vanilla_definitions").defaults.prepare;
pub const definition_provider = @import("vanilla_definitions").definition_provider;
pub const Vanilla = @import("vanilla_definitions").defaults.Vanilla;
pub const Crafting = @import("vanilla_crafting").crafting_registry.Crafting;
pub const Furnaces = @import("vanilla_furnaces").furnaces.Furnaces;
pub const Recipes = @import("vanilla_crafting").recipe_registry.Recipes;
pub const CampfireRecipes = @import("vanilla_campfires").campfire_recipes.CampfireRecipes;
pub const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;
pub const Loot = @import("vanilla_items").loot_registry.Loot;
pub const Dimensions = @import("vanilla_content").dimensions.Dimensions;
pub const Blocks = @import("vanilla_content").blocks.Blocks;
pub const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
pub const RecipeCommands = @import("vanilla_containers").recipe_commands.RecipeCommands;
pub const RecipeBook = @import("vanilla_containers").recipe_book.RecipeBook;
pub const InventoryMenus = @import("vanilla_containers").inventory_menus.InventoryMenus;
pub const CreativeInventory = @import("vanilla_inventory").creative_inventory.CreativeInventory;
pub const InventoryCapacity = @import("vanilla_inventory").inventory_capacity.InventoryCapacity;
pub const Items = @import("vanilla_items").items.Items;
pub const ItemProperties = @import("vanilla_items").item_properties.ItemProperties;
pub const Durability = @import("vanilla_items").item_properties.Durability;
pub const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
pub const EquipmentSlots = @import("vanilla_items").item_properties.EquipmentSlots;
pub const Lore = @import("vanilla_items").item_lore.Lore;
pub const item_lore = @import("vanilla_items").item_lore;
pub const item_components = @import("vanilla_items").item_components;
pub const item_data = @import("vanilla_items").item_data;
pub const ItemMerging = @import("vanilla_item_entities").item_merging.ItemMerging;
pub const ItemPickup = @import("vanilla_inventory").item_pickup.ItemPickup;
pub const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
pub const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
pub const EntityCollisions = @import("vanilla_bodies").entity_collisions.EntityCollisions;
pub const Levels = @import("vanilla_bodies").levels.Levels;
pub const PlayerMoves = @import("player_moves.zig").PlayerMoves;
pub const clip = @import("vanilla_bodies").clip;
pub const mth = @import("vanilla_bodies").mth;
pub const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
pub const ItemUse = @import("vanilla_blocks").item_use.ItemUse;
pub const ItemActions = @import("vanilla_items").item_actions.ItemActions;
pub const item_actions = @import("vanilla_items").item_actions;
pub const Enchantments = @import("vanilla_items").enchantments.Enchantments;
pub const ItemContent = @import("vanilla_items").item_content.ItemContent;
pub const Experience = @import("vanilla_survival").experience.Experience;
pub const ItemTick = @import("vanilla_inventory").item_tick.ItemTick;
pub const BlockLoot = @import("vanilla_blocks").block_loot.BlockLoot;
pub const Mining = @import("vanilla_blocks").mining.Mining;
pub const Growth = @import("vanilla_blocks").growth.Growth;
pub const Rain = @import("vanilla_bodies").rain.Rain;
pub const Fire = @import("vanilla_blocks").fire.Fire;
pub const FireStarters = @import("vanilla_blocks").fire_starters.FireStarters;
pub const Fluids = @import("vanilla_blocks").fluids.Fluids;
pub const Buckets = @import("vanilla_blocks").buckets.Buckets;
pub const ToolActions = @import("vanilla_blocks").tool_actions.ToolActions;
pub const Mobs = @import("vanilla_mobs").mobs.Mobs;
pub const Species = @import("vanilla_mobs").mob.Species;
pub const mob_state = @import("vanilla_mobs").mob;
pub const Cow = @import("vanilla_cow").Cow;
pub const Sheep = @import("vanilla_sheep").Sheep;
pub const SheepWool = @import("vanilla_sheep").Wool;
pub const Skeleton = @import("vanilla_skeleton").Skeleton;
pub const SleepDebug = @import("vanilla_debug").SleepDebug;
pub const MovementChecks = @import("vanilla_debug").MovementChecks;
pub const difficulty = @import("vanilla_difficulty");
pub const Difficulty = difficulty.Difficulty;
pub const DifficultyCommands = difficulty.DifficultyCommands;
pub const LocalDifficulty = difficulty.LocalDifficulty;
pub const mob_goals = @import("vanilla_mobs").goals;
pub const SpawnEggs = @import("vanilla_mobs").spawn_eggs.SpawnEggs;
pub const Melee = @import("vanilla_mobs").melee.Melee;
pub const Projectiles = @import("vanilla_mobs").projectiles.Projectiles;
pub const Ranged = @import("vanilla_mobs").ranged.Ranged;
pub const MobInteraction = @import("vanilla_mobs").mob_interaction.MobInteraction;
pub const Boats = @import("vanilla_mobs").boats.Boats;
pub const BoatItems = @import("vanilla_mobs").boat_items.BoatItems;
pub const Explosions = @import("vanilla_blocks").explosions.Explosions;
pub const Tnt = @import("vanilla_mobs").tnt.Tnt;
pub const FallingBlocks = @import("vanilla_falling_blocks").falling_blocks.FallingBlocks;
pub const ConcretePowder = @import("vanilla_falling_blocks").concrete_powder.ConcretePowder;
pub const Anvils = @import("vanilla_falling_blocks").anvils.Anvils;
pub const Placement = @import("vanilla_blocks").placement.Placement;
pub const BlockWrites = @import("world_blocks").BlockWrites;
pub const BlockEvents = @import("vanilla_blocks").block_events.BlockEvents;
pub const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
pub const container_storage = @import("vanilla_containers").containers;
pub const furnace_state = @import("vanilla_furnaces").furnace_blocks;
pub const campfire_state = @import("vanilla_campfires").campfires;
pub const sign_text = @import("vanilla_blocks").sign_text;
pub const content_components = @import("vanilla_definitions").content_components;
pub const Containers = @import("vanilla_containers").containers.Containers;
pub const BlockEntityTicks = @import("vanilla_containers").containers.BlockEntityTicks;
pub const Chests = @import("vanilla_chests").chests.Chests;
pub const FurnaceBlocks = @import("vanilla_furnaces").furnace_blocks.FurnaceBlocks;
pub const CraftingTables = @import("vanilla_crafting_tables").crafting_tables.CraftingTables;
pub const Doors = @import("vanilla_blocks").doors.Doors;
pub const Cake = @import("vanilla_blocks").cake.Cake;
pub const Campfires = @import("vanilla_campfires").campfires.Campfires;
pub const Candles = @import("vanilla_blocks").candles.Candles;
pub const Signs = @import("vanilla_blocks").signs.Signs;
pub const SignEntities = @import("vanilla_blocks").signs.SignEntities;
pub const Equipment = @import("vanilla_equipment").equipment.Equipment;
pub const item = @import("vanilla_item_entities").item;
pub const Flat = @import("vanilla_world").flat.Flat;
pub const RegistryIdentity = @import("vanilla_content").registry_identity.RegistryIdentity;

/// What the game's own registries compile to, from the build: a start takes it instead of compiling.
const compiled = @import("compiled_registries");

const defaults = lightning_rod.plugin.compose(.{
    lightning_rod.plugin.configured(Items.Registry, compiled.items(Items.Registry.Configuration)),
    lightning_rod.plugin.configured(Blocks, compiled.blocks(Blocks.Configuration)),
    // What signs send clients, at most, before terrain sizes what it reads.
    lightning_rod.plugin.configured(SignEntities, .{}),
    lightning_rod.plugin.configured(Dimensions, compiled.dimensions(Dimensions.Configuration)),
    lightning_rod.plugin.configured(Enchantments.Registry, compiled.enchantments(Enchantments.Registry.Configuration)),
    lightning_rod.plugin.configured(ClientRegistries, compiled.client(ClientRegistries.Configuration)),
    lightning_rod.plugin.configured(Recipes, compiled.recipes(Recipes.Configuration)),
    lightning_rod.plugin.configured(RecipeBook.Registry, compiled.book(RecipeBook.Registry.Configuration)),
    // Loot tables, which recipe types may smelt for.
    lightning_rod.plugin.configured(Loot, compiled.loot(Loot.Configuration)),
    // Recipe types, each compiling its own and giving the book its part.
    lightning_rod.plugin.configured(Crafting, compiled.crafting(Crafting.Configuration)),
    lightning_rod.plugin.configured(Furnaces, compiled.furnaces(Furnaces.Configuration)),
    lightning_rod.plugin.configured(CampfireRecipes, compiled.campfires(CampfireRecipes.Configuration)),
    lightning_rod.plugin.configured(Mining.Registry, compiled.mining(Mining.Registry.Configuration)),
    lightning_rod.plugin.configured(Placement.Registry, compiled.placement(Placement.Registry.Configuration)),
    lightning_rod.plugin.configured(Vanilla, .{}),
    lightning_rod.plugin.configured(RecordWorkspaces, .{}),
    lightning_rod.plugin.configured(sessions.World, .{}),
    lightning_rod.plugin.configured(RegistryIdentity, RegistryIdentity.Configuration{}),
    lightning_rod.plugin.configured(Packets, Packets.Configuration{}),
    lightning_rod.plugin.configured(Input, Input.Configuration{}),
    lightning_rod.plugin.configured(PayloadChannels.Play, PayloadChannels.Play.Configuration{}),
    lightning_rod.plugin.configured(Worlds, Worlds.Configuration{}),
    lightning_rod.plugin.configured(VanillaWorlds, VanillaWorlds.Configuration{}),
    lightning_rod.plugin.configured(Chunks, Chunks.Configuration.forPlayers((Players.Configuration{}).maximum)),
    lightning_rod.plugin.configured(Spawn, Spawn.Configuration{}),
    // Players are entities: they place themselves among them as they come and go.
    lightning_rod.plugin.configured(Entities, Entities.Configuration.forPlayers((Players.Configuration{}).maximum)),
    lightning_rod.plugin.configured(Players, Players.Configuration{}),
    // What each kind sends of its entities, as it registers: run once entities ticked.
    lightning_rod.plugin.configured(EntitySyncs, .{}),
    // What clients have applied, marked before and after what each tick sends them.
    lightning_rod.plugin.configured(Markers, .{}),
    // Players' turns: among entities, and as connections tick.
    lightning_rod.plugin.configured(PlayerTicks, .{}),
    lightning_rod.plugin.configured(WorldBorder, WorldBorder.Configuration{}),
    lightning_rod.plugin.configured(PlayerStates, PlayerStates.Configuration{}),
    lightning_rod.plugin.configured(Domains, Domains.Configuration{}),
    // The blocks of what the domains reach, in memory before anything ticks in them.
    lightning_rod.plugin.configured(WorldBlocks, WorldBlocks.Configuration{ .blocks_of = game_data.registry.block_state_to_block }),
    lightning_rod.plugin.configured(EntityColumns, .{}),
    lightning_rod.plugin.configured(Ticks, Ticks.Configuration{}),
    lightning_rod.plugin.configured(RandomTicks.Registry, RandomTicks.Registry.Configuration{ .states = @intCast(game_data.registry.block_state_names.len) }),
    lightning_rod.plugin.configured(Visibility, Visibility.Configuration{}),
    lightning_rod.plugin.configured(Bossbars, Bossbars.Configuration{}),
    lightning_rod.plugin.configured(Time, Time.Configuration{}),
    lightning_rod.plugin.configured(LevelRandom, LevelRandom.Configuration{}),
    lightning_rod.plugin.configured(Weather, Weather.Configuration{}),
    lightning_rod.plugin.configured(Environment, Environment.Configuration{}),
    lightning_rod.plugin.configured(Difficulty, Difficulty.Configuration{}),
    // After the clock, as vanilla counts inhabited time after ServerLevel.tickTime.
    lightning_rod.plugin.configured(LocalDifficulty, .{}),
    lightning_rod.plugin.configured(Chat, Chat.Configuration{}),
    lightning_rod.plugin.configured(PlayerChat, PlayerChat.Configuration{}),
    lightning_rod.plugin.configured(JoinLeaveMessages, JoinLeaveMessages.Configuration{}),
    lightning_rod.plugin.configured(commands.Commands, commands.Commands.Configuration{}),
    lightning_rod.plugin.configured(Operators, Operators.Configuration{}),
    lightning_rod.plugin.configured(TeleportCommands, TeleportCommands.Configuration{}),
    lightning_rod.plugin.configured(GamemodeCommands, GamemodeCommands.Configuration{}),
    lightning_rod.plugin.configured(TimeCommands, TimeCommands.Configuration{}),
    lightning_rod.plugin.configured(WeatherCommands, WeatherCommands.Configuration{}),
    lightning_rod.plugin.configured(DifficultyCommands, DifficultyCommands.Configuration{}),
    lightning_rod.plugin.configured(WorldBorderCommands, WorldBorderCommands.Configuration{}),
    lightning_rod.plugin.configured(Reload, Reload.Configuration{}),
    lightning_rod.plugin.configured(ReloadCommands, ReloadCommands.Configuration{}),
    lightning_rod.plugin.configured(CommandDispatch, CommandDispatch.Configuration{}),
    lightning_rod.plugin.configured(ChatCommands, ChatCommands.Configuration{}),
    lightning_rod.plugin.configured(InventoryCapacity, .{}),
    lightning_rod.plugin.configured(Inventories, Inventories.Configuration{ .cache_items = crafting.maximum_inputs + 1, .format = @import("vanilla_items").item_data.format }),
    lightning_rod.plugin.configured(Items, Items.Configuration{}),
    lightning_rod.plugin.configured(ItemProperties, ItemProperties.Configuration{}),
    lightning_rod.plugin.configured(Durability, Durability.Configuration{}),
    lightning_rod.plugin.configured(EquipmentSlots, EquipmentSlots.Configuration{}),
    lightning_rod.plugin.configured(EquipmentAttributes, .{}),
    lightning_rod.plugin.configured(ItemActions, .{}),
    lightning_rod.plugin.configured(Enchantments, .{}),
    lightning_rod.plugin.configured(ItemCooldowns, .{}),
    lightning_rod.plugin.configured(ItemUsing, .{}),
    lightning_rod.plugin.configured(ItemContent, .{}),
    lightning_rod.plugin.configured(Lore, Lore.Configuration{}),
    // How bodies meet each other, which every kind that moves asks.
    lightning_rod.plugin.configured(EntityCollisions, .{}),
    // The damage every kind of body takes, which blocks register theirs with.
    lightning_rod.plugin.configured(DamageTypes, .{}),
    // The world as bodies read it, which every kind that moves reads through.
    lightning_rod.plugin.configured(Levels, Levels.Configuration{}),
    // A player's move is checked against the world as the bodies read it.
    lightning_rod.plugin.configured(PlayerMoves, .{}),
    // What bodies do to the blocks they meet.
    lightning_rod.plugin.configured(BlockEdits, .{}),
    // What blocks without a plugin of their own do to bodies, before any section is in memory.
    lightning_rod.plugin.configured(BlockBehaviours, .{}),
    // What is struck answers for itself, to melee, projectiles and interactions.
    lightning_rod.plugin.configured(Hits, .{}),
    lightning_rod.plugin.configured(ItemEntities, ItemEntities.Configuration{}),
    lightning_rod.plugin.configured(ItemPhysics, ItemPhysics.Configuration{}),
    lightning_rod.plugin.configured(ItemMerging, ItemMerging.Configuration{}),
    lightning_rod.plugin.configured(BlockActions, BlockActions.Configuration{}),
    lightning_rod.plugin.configured(PlayerInventory, PlayerInventory.Configuration{}),
    lightning_rod.plugin.configured(HeldItems, .{}),
    lightning_rod.plugin.configured(Lighting, Lighting.Configuration{}),
    // Whether it rains on a place, which puts out what burns and which fire and mobs ask.
    lightning_rod.plugin.configured(Rain, Rain.Configuration{}),
    lightning_rod.plugin.configured(Experience, .{}),
    // What blocks drop as they break, every way they break.
    lightning_rod.plugin.configured(BlockLoot, BlockLoot.Configuration{}),
    lightning_rod.plugin.configured(Containers, Containers.Configuration{}),
    // The kinds of container, each registering its menu and how it ticks.
    lightning_rod.plugin.configured(Chests, .{}),
    lightning_rod.plugin.configured(FurnaceBlocks, FurnaceBlocks.Configuration{}),
    lightning_rod.plugin.configured(CraftingTables, .{}),
    // Before terrain, which sizes what it reads by what campfires send.
    lightning_rod.plugin.configured(Campfires, Campfires.Configuration{}),
    lightning_rod.plugin.configured(InventoryMenus, InventoryMenus.Configuration{}),
    lightning_rod.plugin.configured(RecipeBook, .{}),
    lightning_rod.plugin.configured(RecipeCommands, .{}),
    lightning_rod.plugin.configured(CreativeInventory, CreativeInventory.Configuration{}),
    lightning_rod.plugin.configured(ItemPickup, ItemPickup.Configuration{}),
    lightning_rod.plugin.configured(ItemTick, ItemTick.Configuration{}),
    lightning_rod.plugin.configured(Flat, Flat.Configuration{}),
    lightning_rod.plugin.configured(Streaming, Streaming.Configuration{}),
    lightning_rod.plugin.configured(Tracking, Tracking.Configuration{}),
    lightning_rod.plugin.configured(Replication, Replication.Configuration{}),
    lightning_rod.plugin.configured(PlayerDamage, .{}),
    lightning_rod.plugin.configured(FallDamage, .{}),
    // What blocks do to players, after Entity.baseTick has burned them.
    lightning_rod.plugin.configured(PlayerBlocks, PlayerBlocks.Configuration{}),
    lightning_rod.plugin.configured(PlayerDeath, .{}),
    // LivingEntity.tickEffects in baseTick, before the item in use and hunger.
    lightning_rod.plugin.configured(StatusEffects, .{}),
    lightning_rod.plugin.configured(EffectCommands, .{}),
    lightning_rod.plugin.configured(Eating, .{}),
    // After damage, deaths and the item in use, as aiStep and FoodData.tick close ServerPlayer.doTick
    // before its health packet.
    lightning_rod.plugin.configured(Hunger, .{}),
    lightning_rod.plugin.configured(BlockSynchronization, BlockSynchronization.Configuration{}),
    // What players' packets changed goes out in their tick, as vanilla's step 8 sends it.
    lightning_rod.plugin.configured(BlockChanges, .{}),
    lightning_rod.plugin.configured(ItemUse, .{}),
    lightning_rod.plugin.configured(Doors, Doors.Configuration{}),
    lightning_rod.plugin.configured(Cake, Cake.Configuration{}),
    lightning_rod.plugin.configured(Candles, Candles.Configuration{}),
    lightning_rod.plugin.configured(Signs, Signs.Configuration{}),
    lightning_rod.plugin.configured(Mining, Mining.Configuration{}),
    lightning_rod.plugin.configured(Placement, Placement.Configuration{}),
    lightning_rod.plugin.configured(Growth, Growth.Configuration{}),
    lightning_rod.plugin.configured(Fire, Fire.Configuration{}),
    lightning_rod.plugin.configured(Fluids, Fluids.Configuration{}),
    lightning_rod.plugin.configured(Buckets, Buckets.Configuration{}),
    lightning_rod.plugin.configured(ToolActions, .{}),
    lightning_rod.plugin.configured(RandomTicks, RandomTicks.Configuration{}),
    lightning_rod.plugin.configured(BlockEvents, .{}),
    lightning_rod.plugin.configured(Explosions, .{}),
    lightning_rod.plugin.configured(Mobs, Mobs.Configuration{}),
    lightning_rod.plugin.configured(Cow, .{}),
    lightning_rod.plugin.configured(Sheep, .{}),
    lightning_rod.plugin.configured(Skeleton, .{}),
    lightning_rod.plugin.configured(Boats, .{}),
    lightning_rod.plugin.configured(BoatItems, .{}),
    lightning_rod.plugin.configured(Tnt, .{}),
    lightning_rod.plugin.configured(FallingBlocks, .{}),
    lightning_rod.plugin.configured(ConcretePowder, .{}),
    lightning_rod.plugin.configured(Anvils, .{}),
    // After the blocks they are used on, whose own use comes first.
    lightning_rod.plugin.configured(FireStarters, FireStarters.Configuration{}),
    lightning_rod.plugin.configured(SpawnEggs, SpawnEggs.Configuration{}),
    lightning_rod.plugin.configured(Melee, .{}),
    lightning_rod.plugin.configured(Projectiles, .{}),
    lightning_rod.plugin.configured(Ranged, .{}),
    lightning_rod.plugin.configured(MobInteraction, MobInteraction.Configuration{}),
    lightning_rod.plugin.configured(EntityTicks, .{}),
    // Block entities after entities, as ServerLevel.tickBlockEntities follows them.
    lightning_rod.plugin.configured(BlockEntityTicks, .{}),
    // Connections after the worlds, as MinecraftServer.tickChildren ticks them.
    lightning_rod.plugin.configured(ConnectionTicks, .{}),
    lightning_rod.plugin.configured(TrackingPass, .{}),
    lightning_rod.plugin.configured(Equipment, Equipment.Configuration{}),
    // After every plugin that adds a turn.
    lightning_rod.plugin.configured(EntitySyncPass, .{}),
    // Last, so what the tick changed is in the store as it ends.
    lightning_rod.plugin.configured(BlockWrites, .{}),
    // The terrain thread is handed what the tick made once it is all written.
    lightning_rod.plugin.configured(TerrainTickEnd, .{}),
    lightning_rod.plugin.configured(MarkersEnd, .{}),
});

pub fn plugins() @TypeOf(defaults) {
    return defaults;
}

/// The random tick rules the plugins above register, in their order, with handlers that never
/// run: what a tool needs to count what acts as the server does, without a simulation. RandomTicks
/// keys the counts it keeps by these rules, so a plugin that registers rules is added here too,
/// and the fuzz server's test holds the two equal.
pub fn randomTickRules(allocator: std.mem.Allocator, blocks: *const Blocks) !*RandomTicks.Registry {
    const rules = try RandomTicks.Registry.init(allocator, .{ .states = @intCast(game_data.registry.block_state_names.len) });
    const unticked: random_ticks.Handler = .init(Unticked, &unticked_context, Unticked.run);
    try Growth.registerRandomTicks(rules, blocks, .{ .grass = unticked, .sugar_cane = unticked, .leaves = unticked });
    try Fire.registerRandomTicks(rules, blocks, unticked);
    return rules;
}

const Unticked = struct {
    unused: u8 = 0,

    fn run(_: *Unticked, _: random_ticks.Hit) !void {
        return error.NoSimulation;
    }
};
var unticked_context: Unticked = .{};
