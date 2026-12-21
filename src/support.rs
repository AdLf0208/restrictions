// Game-side glue for Restrictions (Attractor/Pusher, every entity the host can move).
//
// The decisions live in `runtime`; this module only reads the game and writes back through the
// host. It is compiled inside the package's own crate, so it names `mod_api` types freely.

use std::sync::{Mutex, OnceLock};

use mod_api::{
    BlockState, EntityInsideEvent, EntityRef, EntityWrite, EquipmentSlot, Host, HostBlockStates,
    HostSide, InsideEffect, ItemKey, LevelHost, LevelRandomHost, PlayerRef, ServerHost,
    StateForPlacementEvent,
};

use crate::runtime::{
    self, Mover, boxes_meet, cell_of, facing_for_yaw, facing_vector, fall_distance_stamp, impulse,
    oneway_fall_stamp, oneway_impulse, push_budget, run_bounds, volume,
};

/// `restrictions:glassboots`, resolved once at registration: the item whose feet
/// slot exempts a player from the One Way shove (upstream's client copy).
static BOOTS: OnceLock<ItemKey> = OnceLock::new();

/// The per-tick equipment record the inside callback consults: one entry per
/// (logical side, entity id) wearing the Glass Boots. The inside callback cannot
/// read equipment, so [`player_tick_post`] refreshes this every tick on both
/// sides; the side is part of the key because a client and a server each have
/// their own entity id space.
static BOOTS_WORN: Mutex<Vec<(bool, u32)>> = Mutex::new(Vec::new());

/// Entity ids whose One Way pass must stamp its exact fall value after their own
/// tick, with the value. The inside write vocabulary has no set-fall-distance
/// (`EntityWrite` ships `ResetFallDistance` only), so the authoritative server
/// writes it at the entity's tick post, in the same tick.
static PENDING_FALL_STAMPS: Mutex<Vec<(u32, f64)>> = Mutex::new(Vec::new());

/// Remember the boots item for the hooks that run outside `register`.
pub(crate) fn boots_key(boots: ItemKey) {
    let _ = BOOTS.set(boots);
}

/// `getStateForPlacement`: a placed Restrictions block keeps the placer's horizontal facing, as
/// McJtyLib's `BaseBlock` does with `OrientationTools.getFacingFromEntity` (its ordinary-case
/// fallback; the placer's height is not part of `PlacementContext`, so no UP/DOWN special case).
pub(crate) fn state_for_placement(
    level: &dyn LevelHost,
    event: &mut StateForPlacementEvent<'_>,
) -> Option<Option<BlockState>> {
    let block = level.state_block(event.state)?;
    if !runtime::orients_on_placement(block) {
        return None;
    }
    let facing = facing_for_yaw(event.context.yaw);
    // Parse `<block>[facing=<direction>]`, the state the block's own default would take with
    // that property set; `None` leaves vanilla's placement answer alone.
    let state = level.block_state_id(&format!("{block}[facing={facing}]"))?;
    Some(Some(state))
}

/// One server tick of a mover: push every entity whose box meets the powered run in front of
/// it (upstream's AABB intersection, not a feet cell).
///
/// The candidate list is the level's **spatial** answer for the run box
/// ([`mod_api::LevelRef::entities_in`]): the engine walks its entity lists once and returns only
/// the entities whose box intersects the run, so resolving a handle happens for the handful that
/// can be pushed, never for the level's whole population. Upstream sweeps every `Entity`
/// (`BaseTileEntity.java:70`), so a dropped stack, an arrow, a boat, an experience orb and a
/// player are all moved. A player's motion belongs to its own client, so its push is relayed with
/// [`PlayerRef::set_velocity`] and skipped while it wears glass boots (upstream's client copy);
/// every other entity takes [`mod_api::EntityRef::push`]. A write the host refuses spends
/// nothing of [`runtime::push_budget`], so a refused candidate never starves the ones behind it.
pub(crate) fn on_tick(mover: Mover, boots: ItemKey, host: &mut dyn ServerHost, pos: [i32; 3]) {
    let dimension = host.dimension();
    let Some(level) = host.level(dimension) else {
        return;
    };
    let Some(state) = level.block_state(&*host, pos) else {
        return;
    };
    let facing = {
        let states = host.block_states();
        state
            .property(&states, "facing")
            .ok()
            .flatten()
            .and_then(facing_vector)
    };
    let Some(facing) = facing else {
        return;
    };
    let signal = level.best_neighbor_signal(&*host, pos).unwrap_or_default();
    let Some(run) = run_bounds(pos, facing, signal) else {
        return;
    };
    let budget = push_budget(signal);
    if budget == 0 {
        return;
    }
    let push = impulse(mover, facing);
    let cells = volume(pos, facing, signal);
    let Some(entities) = level.entities_in(&*host, run[0], run[1]) else {
        return;
    };
    // The level's players, once per tick: a player is swept like any entity, but its push is
    // relayed to its client (and glass boots skip it).
    let players: Vec<PlayerRef> = host.players().server_players().to_vec();
    let player_ids: Vec<u32> = players.iter().map(|player| player.entity().id()).collect();
    let mut pushed = 0;
    for entity in entities {
        if pushed >= budget {
            break;
        }
        let met = match entity.bounding_box(&*host) {
            Some(bounds) => boxes_meet(run, bounds),
            // Kinds without a box: keep the feet-cell test rather than drop them.
            None => entity
                .position(&*host)
                .is_some_and(|feet| cells.contains(&cell_of(feet))),
        };
        if !met {
            continue;
        }
        let player = if runtime::is_player(entity.id(), &player_ids) {
            players
                .iter()
                .copied()
                .find(|player| player.entity().id() == entity.id())
        } else {
            None
        };
        if let Some(player) = player {
            if push_player(host, player, boots, push) {
                pushed += 1;
            }
            continue;
        }
        // `Entity.push`: an impulse added to the velocity, never a teleport (upstream's call).
        // The host refuses a kind it does not simulate, and a refusal is free.
        if !entity.push(host, push) {
            continue;
        }
        // Upstream's lift clause (`BaseTileEntity.java:73-75`), read after the push: an
        // UP-facing mover stamps `fallDistance = 1.0` while the entity's vertical velocity
        // is above -0.5, so the lift is not banked as a fall. A kind that keeps no fall
        // distance (a dropped stack) refuses the write; that refusal is free too.
        let velocity_y = entity.velocity(&*host).map(|velocity| velocity[1]);
        if let Some(stamp) = velocity_y.and_then(|vy| fall_distance_stamp(facing, vy)) {
            entity.set_fall_distance(host, stamp);
        }
        pushed += 1;
    }
}

/// One Way: upstream's `entityInside` shoves every entity inside the block along its facing
/// and, facing UP, stamps its fall distance while the post-push vertical velocity is above
/// −0.5 (`OneWayBlock.java:41-57`). The block declares an empty movement collision, so the
/// inside walk reaches it and this part hears it. The shove is queued on the step collector:
/// a `run_before` write runs even when its anchor effect was not queued (the SDK's own
/// contract), so the anchor stays vanilla's and the port adds no effect of its own.
///
/// Two writes need help the inside vocabulary does not give directly:
/// - the Glass Boots gate (upstream's client copy skips a player wearing them): the
///   equipment is read in [`player_tick_post`] and this callback only looks the record up;
/// - the exact fall value `1.0`: the vocabulary has `ResetFallDistance` (0.0) only, so the
///   server queues the value for the entity's own tick post and the client keeps the reset.
pub(crate) fn oneway_inside(host: &mut dyn LevelRandomHost, event: &mut EntityInsideEvent<'_>) {
    let Some(facing) = host
        .state_property(event.state, "facing")
        .and_then(facing_vector)
    else {
        return;
    };
    let client_side = host.is_client_side();
    let entity = u32::try_from(event.entity).ok();
    let wearing = entity.is_some_and(|id| wearing_boots(client_side, id));
    let push_allowed = runtime::oneway_push_allowed(event.kind, wearing);
    let velocity_y = host.swept_entity().map(|swept| swept.velocity[1]);
    let effects = &mut *event.effects;
    if push_allowed {
        effects.run_before(
            InsideEffect::Freeze,
            EntityWrite::Push(oneway_impulse(facing)),
        );
    }
    let stamp = velocity_y.and_then(|vy| oneway_fall_stamp(facing, vy));
    match (client_side, stamp, entity) {
        // The client has no set-fall-distance write: the closest is the reset, a
        // recorded deviation from upstream's 1.0 (the server is authoritative).
        (true, Some(_), _) => {
            effects.run_before(InsideEffect::Freeze, EntityWrite::ResetFallDistance);
        }
        (false, Some(stamp), Some(id)) => queue_fall_stamp(id, stamp),
        _ => {}
    }
}

/// The stack in a living entity's feet slot, read through either side's host.
fn wears_boots(host: &dyn Host, entity: EntityRef, boots: ItemKey) -> bool {
    host.living(entity)
        .and_then(|living| living.equipment(host, EquipmentSlot::Feet))
        .is_some_and(|stack| stack.item() == boots)
}

/// Replace this side's record for one entity (one entry, wearing or not).
fn record_boots(client_side: bool, entity: u32, wearing: bool) {
    let mut worn = BOOTS_WORN
        .lock()
        .expect("restrictions: the boots record lock is poisoned");
    worn.retain(|&(side, id)| side != client_side || id != entity);
    if wearing {
        worn.push((client_side, entity));
    }
}

/// Whether this side's record says the entity wears the Glass Boots.
fn wearing_boots(client_side: bool, entity: u32) -> bool {
    BOOTS_WORN
        .lock()
        .expect("restrictions: the boots record lock is poisoned")
        .contains(&(client_side, entity))
}

/// Queue one exact fall value for the entity's tick post; one entry per entity.
fn queue_fall_stamp(entity: u32, stamp: f64) {
    let mut pending = PENDING_FALL_STAMPS
        .lock()
        .expect("restrictions: the fall stamp lock is poisoned");
    if !pending.iter().any(|&(id, _)| id == entity) {
        pending.push((entity, stamp));
    }
}

/// Write the queued exact fall value on the entity the tick post names.
fn apply_fall_stamp(host: &mut dyn ServerHost, entity: u32) {
    let stamp = {
        let mut pending = PENDING_FALL_STAMPS
            .lock()
            .expect("restrictions: the fall stamp lock is poisoned");
        let Some(index) = pending.iter().position(|&(id, _)| id == entity) else {
            return;
        };
        pending.remove(index).1
    };
    if let Some(entity) = host.entity(entity) {
        entity.set_fall_distance(host, stamp);
    }
}

/// After a player's tick on either side: refresh the Glass Boots record for this
/// player (one read of its feet slot), and on the server write a One Way fall
/// stamp the player's pass queued. The record is all the inside callback can
/// see; it carries no game handle beyond the tick it was read in.
pub(crate) fn player_tick_post(host: HostSide<'_>, player: PlayerRef) {
    let Some(boots) = BOOTS.get().copied() else {
        return;
    };
    let entity = player.entity();
    let id = entity.id();
    match host {
        HostSide::Server(host) => {
            record_boots(false, id, wears_boots(&*host, entity, boots));
            apply_fall_stamp(host, id);
        }
        HostSide::Client(host) => record_boots(true, id, wears_boots(&*host, entity, boots)),
    }
}

/// After an entity's own tick: write a One Way fall stamp its pass queued.
pub(crate) fn entity_tick_post(host: &mut dyn ServerHost, entity: u32) {
    apply_fall_stamp(host, entity);
}

/// Upstream's client copy for one player (`BaseTileEntity.java:80-98`): a player wearing
/// `restrictions:glassboots` is skipped, everybody else gets the impulse added to the velocity
/// its client last reported and written back with [`mod_api::PlayersServerHost::player_set_velocity`],
/// which tells that client.
fn push_player(
    host: &mut dyn ServerHost,
    player: PlayerRef,
    boots: ItemKey,
    push: [f64; 3],
) -> bool {
    let entity = player.entity();
    let Some(living) = host.living(entity) else {
        return false;
    };
    let wearing_glassboots = living
        .equipment(&*host, EquipmentSlot::Feet)
        .is_some_and(|stack| stack.item() == boots);
    if !runtime::player_push_allowed(wearing_glassboots) {
        return false;
    }
    let Some(velocity) = entity.velocity(&*host) else {
        return false;
    };
    player.set_velocity(
        host,
        [
            velocity[0] + push[0],
            velocity[1] + push[1],
            velocity[2] + push[2],
        ],
    )
}
