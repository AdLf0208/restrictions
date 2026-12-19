// Game-side glue for Restrictions (Attractor/Pusher, every entity the host can move).
//
// The decisions live in `runtime`; this module only reads the game and writes back through the
// host. It is compiled inside the package's own crate, so it names `mod_api` types freely.

use mod_api::{
    BlockState, EntityInsideEvent, EntityWrite, EquipmentSlot, HostBlockStates, InsideEffect,
    ItemKey, LevelHost, LevelRandomHost, PlayerRef, ServerHost, StateForPlacementEvent,
};

use crate::runtime::{
    self, Mover, boxes_meet, cell_of, facing_for_yaw, facing_vector, fall_distance_stamp, impulse,
    oneway_fall_reset, oneway_impulse, push_budget, run_bounds, volume,
};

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
/// and, facing UP, clears the banked fall while the post-push vertical velocity is above −0.5
/// (`OneWayBlock.java:41-48`). The block declares an empty movement collision, so the inside
/// walk reaches it and this part hears it. The shove is queued on the step collector: a
/// `run_before` write runs even when its anchor effect was not queued (the SDK's own
/// contract), so the anchor stays vanilla's and the port adds no effect of its own.
pub(crate) fn oneway_inside(host: &mut dyn LevelRandomHost, event: &mut EntityInsideEvent<'_>) {
    let Some(facing) = host
        .state_property(event.state, "facing")
        .and_then(facing_vector)
    else {
        return;
    };
    let velocity_y = host.swept_entity().map(|swept| swept.velocity[1]);
    let effects = &mut *event.effects;
    effects.run_before(
        InsideEffect::Freeze,
        EntityWrite::Push(oneway_impulse(facing)),
    );
    if velocity_y.is_some_and(|vy| oneway_fall_reset(facing, vy)) {
        // The pin's inside vocabulary has `ResetFallDistance` (0.0), not a set to
        // upstream's 1.0; the difference is recorded in notes.md.
        effects.run_before(InsideEffect::Freeze, EntityWrite::ResetFallDistance);
    }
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
