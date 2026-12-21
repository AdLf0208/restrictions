// Restrictions for Horizon — the mover logic (pure).
//
// Ported from Restrictions 1.21-7.0.3 (McJtyMods/Restrictions, MIT) for
// Minecraft 1.21.1 NeoForge. Upstream source read for behaviour only; this is a
// clean-room Rust rewrite.
//
// Slice 1: the Attractor and Pusher blocks move entities whose bounding box
// meets the run in front of the block, `signal` cells deep (0 = off). Each tick
// adds ±0.1 blocks/tick along the facing (upstream's AABB intersection).
// Slice 2 widens the sweep from mobs to every entity the host can push: a
// dropped stack, an arrow, a boat and an experience orb are moved as the cow is.
// Slice 4 adds the player: its push is relayed to its own client
// (`PlayerRef::set_velocity`), and a player wearing glass boots is skipped as
// upstream's client copy skips them.

pub const ATTRACTOR: &str = "restrictions:attractor";
pub const PUSHER: &str = "restrictions:pusher";
pub const ONEWAY: &str = "restrictions:oneway";
pub const ONEWAY_WALL: &str = "restrictions:oneway_wall";

/// A block that moves entities in front of it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mover {
    Attractor,
    Pusher,
}

/// The mover a block id is, if any.
pub fn mover_for(block: &str) -> Option<Mover> {
    match block {
        ATTRACTOR => Some(Mover::Attractor),
        PUSHER => Some(Mover::Pusher),
        _ => None,
    }
}

/// Whether a block id orients to its placer: all four carried blocks declare
/// the six-way `facing` property and use McJtyLib's rotation placement.
pub fn orients_on_placement(block: &str) -> bool {
    matches!(block, ATTRACTOR | PUSHER | ONEWAY | ONEWAY_WALL)
}

/// The horizontal `facing` a block takes when a placer with `yaw` places it:
/// the direction toward the placer, as `Direction.fromYRot(yaw).getOpposite()`
/// (McJtyLib `OrientationTools.getFacingFromEntity`'s ordinary-case fallback).
pub fn facing_for_yaw(yaw: f32) -> &'static str {
    // `Direction.fromYRot` maps floor(yaw / 90 + 0.5) & 3 to
    // SOUTH, WEST, NORTH, EAST; the block faces the opposite way, the placer.
    let quarter = ((f64::from(yaw) / 90.0 + 0.5).floor() as i64 & 3) as u8;
    match quarter {
        0 => "north",
        1 => "east",
        2 => "south",
        _ => "west",
    }
}

/// The unit vector of a six-way `facing` property (minecraft's axis names).
pub fn facing_vector(facing: &str) -> Option<[i32; 3]> {
    Some(match facing {
        "north" => [0, 0, -1],
        "south" => [0, 0, 1],
        "west" => [-1, 0, 0],
        "east" => [1, 0, 0],
        "up" => [0, 1, 0],
        "down" => [0, -1, 0],
        _ => return None,
    })
}

/// The cells in front of `pos` that a signal powers: `pos + facing*1 …
/// pos + facing*signal`, the block's own cell excluded. Empty at signal 0.
pub fn volume(pos: [i32; 3], facing: [i32; 3], signal: i32) -> Vec<[i32; 3]> {
    if signal <= 0 {
        return Vec::new();
    }
    (1..=signal)
        .map(|step| {
            [
                pos[0] + facing[0] * step,
                pos[1] + facing[1] * step,
                pos[2] + facing[2] * step,
            ]
        })
        .collect()
}

/// The velocity added to a mob in the volume each tick: the attractor pulls
/// toward the block (−0.1 along the facing), the pusher pushes away (+0.1).
pub fn impulse(mover: Mover, facing: [i32; 3]) -> [f64; 3] {
    let sign = match mover {
        Mover::Attractor => -0.1,
        Mover::Pusher => 0.1,
    };
    [
        f64::from(facing[0]) * sign,
        f64::from(facing[1]) * sign,
        f64::from(facing[2]) * sign,
    ]
}

/// The block cell a mob's feet position is in.
pub fn cell_of(pos: [f64; 3]) -> [i32; 3] {
    [
        pos[0].floor() as i32,
        pos[1].floor() as i32,
        pos[2].floor() as i32,
    ]
}

/// The world-space box of the powered run (`volume`) as `[min, max]` corners,
/// one full block per cell. `None` when the signal is off (no run).
///
/// Upstream intersects the entity's bounding box with the run's AABB
/// (`BaseTileEntity.getValidEntities` → `level.getEntitiesOfClass` over the
/// run), so a mob whose feet are below the block plane but whose body reaches
/// into the run is still moved. This is that box.
pub fn run_bounds(pos: [i32; 3], facing: [i32; 3], signal: i32) -> Option<[[f64; 3]; 2]> {
    let cells = volume(pos, facing, signal);
    let first = *cells.first()?;
    let last = *cells.last()?;
    let mut min = [0.0; 3];
    let mut max = [0.0; 3];
    for axis in 0..3 {
        let (a, b) = (first[axis], last[axis]);
        min[axis] = f64::from(a.min(b));
        max[axis] = f64::from(a.max(b) + 1);
    }
    Some([min, max])
}

/// Vanilla `AABB.intersects`: two boxes meet when every axis overlaps
/// strictly, so boxes that only touch at a face do not.
pub fn boxes_meet(a: [[f64; 3]; 2], b: [[f64; 3]; 2]) -> bool {
    (0..3).all(|axis| a[0][axis] < b[1][axis] && a[1][axis] > b[0][axis])
}

/// Entities one mover is willing to push per powered cell of its run.
///
/// A run cell is one block; four entities in it is already a pile — a mob, a
/// dropped stack, an arrow, a boat, an orb, all the same sweep. This is the
/// per-mover work bound: the level hands the mover only the entities whose box
/// meets the run (a spatial lookup, [`run_bounds`]), and the pushes are capped
/// so no arrangement of entities can make one mover touch an unbounded set.
pub const ENTITIES_PER_CELL: usize = 4;

/// How many entities one mover may push in a tick: [`ENTITIES_PER_CELL`] per
/// powered cell, zero when the signal is off.
pub fn push_budget(signal: i32) -> usize {
    usize::try_from(signal.max(0)).unwrap_or(0) * ENTITIES_PER_CELL
}

/// Whether a mover sweeps the entity `id` that its run caught.
///
/// Upstream swept every `Entity` in the volume — `getEntitiesOfClass(Entity.class, …)`
/// (`BaseTileEntity.java:70`) is a cow, a dropped stack, an arrow, a boat, an experience orb
/// and a player alike. What differs is the write: a player's motion is owned by its client,
/// so its push is relayed with [`PlayerRef::set_velocity`](mod_api::PlayerRef), every other
/// entity's with [`EntityRef::push`](mod_api::EntityRef::push).
pub fn is_player(id: u32, players: &[u32]) -> bool {
    players.contains(&id)
}

/// The item whose boots exempt a player from the mover's push.
pub const GLASSBOOTS: &str = "restrictions:glassboots";

/// Whether a player wearing the Glass Boots feels a mover's push.
///
/// Upstream applies the force to a player from its own client
/// (`BaseTileEntity.java:80-98`) and that copy is skipped for a player wearing
/// `restrictions:glassboots` (`GlassBoots.java:33-35`). The port relays that same client
/// copy through `PlayerRef::set_velocity`, so the boots skip it here too: any other boots,
/// or none, leave it in place.
pub fn player_push_allowed(wearing_glassboots: bool) -> bool {
    !wearing_glassboots
}

/// The vertical velocity above which an up-facing mover keeps stamping the fall
/// distance: upstream's literal `-0.5` (`BaseTileEntity.java:73-75`).
pub const FALL_STAMP_ABOVE: f64 = -0.5;

/// The fall distance a mover stamps on an entity it just pushed, if any.
///
/// Upstream, after the push (`BaseTileEntity.java:73-75`): when the mover faces
/// UP and the entity's vertical velocity is above [`FALL_STAMP_ABOVE`],
/// `fallDistance` is forced to `1.0`, so a lift is not banked as a fall. The
/// pin's `EntityRef::set_fall_distance` writes exactly that value; its
/// `reset_fall_distance` helper would write `0.0`, a different number.
pub fn fall_distance_stamp(facing: [i32; 3], velocity_y: f64) -> Option<f64> {
    (facing[1] > 0 && velocity_y > FALL_STAMP_ABOVE).then_some(1.0)
}

/// The One Way block's shove along its facing, per tick and per entity: the
/// Pusher's impulse is 0.1, and `OneWayBlock.java:41-48` adds `facing * 0.2`.
pub const ONEWAY_PUSH: f64 = 0.2;

/// The velocity the One Way block adds to an entity inside it, along its facing.
///
/// Upstream's `entityInside` shoves every entity, on both sides
/// (`OneWayBlock.java:41-57`); the port hears it in `BlockPart::entity_inside` and
/// queues the same write. A no-collision block is what lets the entity be inside.
pub fn oneway_impulse(facing: [i32; 3]) -> [f64; 3] {
    [
        f64::from(facing[0]) * ONEWAY_PUSH,
        f64::from(facing[1]) * ONEWAY_PUSH,
        f64::from(facing[2]) * ONEWAY_PUSH,
    ]
}

/// The fall distance an UP-facing One Way stamps on a rising pass, if any.
///
/// Upstream runs this **after** the shove (`OneWayBlock.java:46-48`), the same
/// clause the movers use (`BaseTileEntity.java:73-75`): only facing UP, and only
/// while the post-push vertical velocity is above [`FALL_STAMP_ABOVE`]. The value
/// is the movers' exact `1.0` (`fallDistance = 1.0F`), not a reset to zero.
pub fn oneway_fall_stamp(facing: [i32; 3], velocity_y: f64) -> Option<f64> {
    (facing[1] > 0 && velocity_y + ONEWAY_PUSH > FALL_STAMP_ABOVE).then_some(1.0)
}

/// Whether the One Way's inside shove is queued for a swept entity.
///
/// Upstream's client copy pushes players only and skips a player wearing
/// `restrictions:glassboots` (`OneWayBlock.java:49-57`). The inside callback
/// cannot read equipment, so the port knows it from the per-tick record
/// (`player_tick_post`): the kind is part of the rule, because a stale record
/// must never gate a mob.
pub fn oneway_push_allowed(kind: &str, wearing_glassboots: bool) -> bool {
    !(kind == "minecraft:player" && wearing_glassboots)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn movers_are_recognised_by_block_id() {
        assert_eq!(mover_for(ATTRACTOR), Some(Mover::Attractor));
        assert_eq!(mover_for(PUSHER), Some(Mover::Pusher));
        assert_eq!(mover_for("restrictions:oneway"), None);
        assert_eq!(mover_for("minecraft:beacon"), None);
    }

    #[test]
    fn facing_vectors_match_minecraft_names() {
        assert_eq!(facing_vector("north"), Some([0, 0, -1]));
        assert_eq!(facing_vector("south"), Some([0, 0, 1]));
        assert_eq!(facing_vector("west"), Some([-1, 0, 0]));
        assert_eq!(facing_vector("east"), Some([1, 0, 0]));
        assert_eq!(facing_vector("up"), Some([0, 1, 0]));
        assert_eq!(facing_vector("down"), Some([0, -1, 0]));
        assert_eq!(facing_vector("sideways"), None);
    }

    #[test]
    fn the_volume_is_the_signal_deep_run_in_front() {
        let pos = [10, 64, 10];
        let east = [1, 0, 0];
        assert!(volume(pos, east, 0).is_empty(), "unpowered is off");
        assert_eq!(volume(pos, east, 1), vec![[11, 64, 10]]);
        assert_eq!(
            volume(pos, east, 3),
            vec![[11, 64, 10], [12, 64, 10], [13, 64, 10]]
        );
        assert_eq!(volume(pos, [0, 1, 0], 2), vec![[10, 65, 10], [10, 66, 10]]);
        assert_eq!(volume(pos, [0, 0, -1], 2), vec![[10, 64, 9], [10, 64, 8]]);
        assert_eq!(volume(pos, east, 15).len(), 15);
    }

    #[test]
    fn attractor_pulls_and_pusher_pushes_along_the_facing() {
        let north = [0, 0, -1];
        assert_eq!(impulse(Mover::Attractor, north), [0.0, 0.0, 0.1]);
        assert_eq!(impulse(Mover::Pusher, north), [0.0, 0.0, -0.1]);
        assert_eq!(impulse(Mover::Attractor, [0, 1, 0]), [0.0, -0.1, 0.0]);
        assert_eq!(impulse(Mover::Pusher, [1, 0, 0]), [0.1, 0.0, 0.0]);
    }

    #[test]
    fn mob_feet_are_assigned_to_their_block_cell() {
        assert_eq!(cell_of([10.5, 64.0, 10.5]), [10, 64, 10]);
        assert_eq!(cell_of([-0.1, 63.9, -0.1]), [-1, 63, -1]);
    }

    #[test]
    fn the_volume_excludes_the_blocks_own_cell() {
        let pos = [0, 64, 0];
        for cell in volume(pos, [0, 0, 1], 15) {
            assert_ne!(cell, pos);
        }
    }

    #[test]
    fn the_run_box_spans_its_cells() {
        // East from x=10: cells 11..=13, so the box is x 11..14, one block
        // wide on y and z.
        assert_eq!(
            run_bounds([10, 64, 10], [1, 0, 0], 3),
            Some([[11.0, 64.0, 10.0], [14.0, 65.0, 11.0]])
        );
        // North is negative z, so min z is the far cell and max z the near one.
        assert_eq!(
            run_bounds([10, 64, 10], [0, 0, -1], 2),
            Some([[10.0, 64.0, 8.0], [11.0, 65.0, 10.0]])
        );
        assert_eq!(
            run_bounds([10, 64, 10], [0, 1, 0], 2),
            Some([[10.0, 65.0, 10.0], [11.0, 67.0, 11.0]])
        );
        assert_eq!(
            run_bounds([10, 64, 10], [1, 0, 0], 0),
            None,
            "off has no run"
        );
    }

    #[test]
    fn a_box_meets_the_run_only_when_it_overlaps() {
        let run = run_bounds([0, 65, 0], [1, 0, 0], 15).expect("signal 15 has a run");
        // A cow standing with its feet on the block plane (y=65).
        assert!(boxes_meet(run, [[3.5, 65.0, 0.5], [4.4, 66.4, 1.5]]));
        // Upstream's case: feet one block below, the body reaches into the run.
        assert!(boxes_meet(run, [[3.5, 64.0, 0.5], [4.4, 65.4, 1.5]]));
        // Two blocks below: the box tops out at 64.4, under the run.
        assert!(!boxes_meet(run, [[3.5, 63.0, 0.5], [4.4, 64.4, 1.5]]));
        // A box that only touches the run's face does not meet it.
        assert!(!boxes_meet(run, [[-0.4, 65.0, 0.5], [1.0, 66.4, 1.5]]));
        // Outside on another axis.
        assert!(!boxes_meet(run, [[3.5, 65.0, 1.5], [4.4, 66.4, 2.5]]));
    }

    #[test]
    fn placement_faces_the_placer_from_the_look_direction() {
        // Yaw 0 looks south, so the block faces north, toward the placer
        // (McJtyLib `OrientationTools.getFacingFromEntity` fallback:
        // `entity.getDirection().getOpposite()`).
        assert_eq!(facing_for_yaw(0.0), "north");
        assert_eq!(facing_for_yaw(90.0), "east");
        assert_eq!(facing_for_yaw(180.0), "south");
        assert_eq!(facing_for_yaw(270.0), "west");
    }

    #[test]
    fn placement_facing_wraps_and_handles_negative_yaw() {
        assert_eq!(facing_for_yaw(-90.0), "west");
        assert_eq!(facing_for_yaw(-180.0), "south");
        assert_eq!(facing_for_yaw(360.0), "north");
        assert_eq!(facing_for_yaw(450.0), "east");
        assert_eq!(facing_for_yaw(44.9), "north");
        assert_eq!(facing_for_yaw(45.0), "east");
        assert_eq!(facing_for_yaw(-45.0), "north");
        assert_eq!(facing_for_yaw(-45.1), "west");
    }

    #[test]
    fn placement_facing_is_always_horizontal() {
        for yaw in [
            -720.0, -270.0, -44.0, 0.0, 45.0, 179.0, 270.0, 360.0, 1080.0,
        ] {
            let facing = facing_vector(facing_for_yaw(yaw))
                .unwrap_or_else(|| panic!("yaw {yaw} did not name a facing"));
            assert_eq!(facing[1], 0, "yaw {yaw} must not face up or down");
        }
    }

    #[test]
    fn the_push_follows_the_placement_facing() {
        // A block placed by a placer looking north (yaw 180) faces south, so
        // its front run and impulse point south: the pusher pushes south and
        // the attractor pulls north, never the default north-facing push.
        let facing = facing_vector(facing_for_yaw(180.0)).expect("yaw 180 is horizontal");
        assert_eq!(facing, [0, 0, 1]);
        assert_eq!(impulse(Mover::Pusher, facing), [0.0, 0.0, 0.1]);
        assert_eq!(impulse(Mover::Attractor, facing), [0.0, 0.0, -0.1]);
    }

    #[test]
    fn a_player_is_swept_through_its_own_client() {
        // Upstream sweeps every `Entity` (`BaseTileEntity.java:70`), a player included. At the
        // campaign pin a player's push is written through its client (`player_set_velocity`),
        // every other entity's through `EntityRef::push`; the id is what tells them apart.
        let players = [41];
        assert!(is_player(41, &players), "a player in the run is a player");
        for id in [42, 43, 44, 45, 46] {
            assert!(!is_player(id, &players), "entity {id} is not a player");
        }
        assert!(!is_player(41, &[]), "no player in the level leaves none");
    }

    #[test]
    fn glass_boots_skip_the_player_push() {
        // Upstream's client copy skips a player wearing glass boots (`GlassBoots.java:33-35`);
        // no boots or any other boots leave the push in place.
        assert!(!player_push_allowed(true), "glass boots skip the push");
        assert!(player_push_allowed(false), "other boots keep it");
    }

    #[test]
    fn dropped_items_and_mobs_share_the_run_s_budget() {
        // The cap is not per kind: a pile of dropped stacks and the mob behind it are one
        // sweep in the level's order, bounded by the same entities-per-powered-cell rule.
        assert_eq!(push_budget(3), 3 * ENTITIES_PER_CELL);
        assert_eq!(push_budget(1), 4, "one powered cell still sweeps a pile");
        assert_eq!(push_budget(0), 0, "an unpowered mover pushes nothing");
    }

    #[test]
    fn a_mover_pushes_at_most_its_run_s_budget_of_entities() {
        // Work per mover is bounded: a run cell can hold a handful of entities, so four per
        // powered cell is generous — and a pathological pile cannot turn one mover into an
        // unbounded loop over the level's population.
        assert_eq!(push_budget(0), 0, "an unpowered mover pushes nothing");
        assert_eq!(push_budget(-3), 0, "a negative signal is off");
        assert_eq!(push_budget(1), 4);
        assert_eq!(push_budget(15), 60);
        assert!(push_budget(15) <= ENTITIES_PER_CELL * 15);
    }

    #[test]
    fn an_upward_mover_stamps_fall_distance_only_while_rising() {
        // Upstream `BaseTileEntity.java:73-75`: after the push, a UP-facing mover
        // forces `fallDistance = 1.0` while the entity's vertical velocity is above
        // -0.5, so a lift is not banked as a fall.
        assert_eq!(fall_distance_stamp([0, 1, 0], 0.02), Some(1.0));
        assert_eq!(fall_distance_stamp([0, 1, 0], -0.4), Some(1.0));
        assert_eq!(
            fall_distance_stamp([0, 1, 0], -0.5),
            None,
            "the bound is strict"
        );
        assert_eq!(fall_distance_stamp([0, 1, 0], -0.6), None);
    }

    #[test]
    fn only_an_upward_mover_stamps_fall_distance() {
        // A horizontal or downward run never banks a fall: the entity keeps its own value.
        assert_eq!(fall_distance_stamp([1, 0, 0], 0.1), None);
        assert_eq!(fall_distance_stamp([0, 0, 1], -0.1), None);
        assert_eq!(fall_distance_stamp([0, -1, 0], 0.1), None);
    }

    #[test]
    fn a_oneway_shoves_along_its_facing_at_twice_the_pusher() {
        // Upstream `OneWayBlock.java:41-48` adds `facing * 0.2` on `entityInside`, for every
        // entity; the Pusher's own impulse is 0.1, so the One Way shove is exactly twice it.
        assert_eq!(oneway_impulse([1, 0, 0]), [0.2, 0.0, 0.0]);
        assert_eq!(oneway_impulse([0, 0, 1]), [0.0, 0.0, 0.2]);
        assert_eq!(oneway_impulse([0, 1, 0]), [0.0, 0.2, 0.0]);
        for facing in [[1, 0, 0], [0, 0, 1], [0, 1, 0], [0, -1, 0]] {
            let pusher = impulse(Mover::Pusher, facing);
            let shove = oneway_impulse(facing);
            for axis in 0..3 {
                assert!(
                    (shove[axis] - 2.0 * pusher[axis]).abs() < 1e-12,
                    "facing {facing:?} axis {axis}: {shove:?} is not twice {pusher:?}"
                );
            }
        }
    }

    #[test]
    fn an_upward_oneway_stamps_the_exact_fall_value() {
        // The clause reads the velocity **after** the shove (`OneWayBlock.java:46-48`), so an
        // UP-facing One Way stamps while vy + 0.2 > -0.5, i.e. while vy > -0.7, and the value
        // is upstream's literal 1.0 (`fallDistance = 1.0F`), not a reset to zero.
        assert_eq!(oneway_fall_stamp([0, 1, 0], 0.0), Some(1.0));
        assert_eq!(oneway_fall_stamp([0, 1, 0], -0.69), Some(1.0));
        assert_eq!(oneway_fall_stamp([0, 1, 0], -0.71), None);
    }

    #[test]
    fn only_an_upward_oneway_stamps_fall() {
        for facing in [[1, 0, 0], [0, 0, 1], [0, -1, 0]] {
            assert_eq!(oneway_fall_stamp(facing, 1.0), None, "{facing:?}");
        }
    }

    #[test]
    fn glass_boots_gate_only_a_player() {
        // Upstream's client copy skips a player wearing `restrictions:glassboots`
        // (`OneWayBlock.java:49-57`). The record is per side and id, so a stale entry must
        // never gate a mob: the kind is part of the rule.
        assert!(!oneway_push_allowed("minecraft:player", true));
        assert!(oneway_push_allowed("minecraft:player", false));
        assert!(oneway_push_allowed("minecraft:cow", true));
    }

    #[test]
    fn the_oneway_block_declares_an_empty_movement_collision() {
        // The shove is only heard when an entity can enter the block: upstream's One Way is
        // `noCollission()` (`OneWayBlock.java:25-36`), and the content expresses that as an
        // empty `collision_shapes` table while the glass outline stays (still selectable and
        // breakable). Without it the inside walk never sweeps the block and the Part is dead.
        let declaration = include_str!("../data/restrictions/horizon/block/oneway.json");
        let compact: String = declaration.chars().filter(|c| !c.is_whitespace()).collect();
        assert!(
            compact.contains("\"collision_shapes\":{\"default\":[]}"),
            "oneway.json must declare an empty movement collision: {declaration}"
        );
    }

    #[test]
    fn the_four_carried_blocks_orient_on_placement() {
        for block in [ATTRACTOR, PUSHER, ONEWAY, ONEWAY_WALL] {
            assert!(orients_on_placement(block), "{block}");
        }
        for block in [
            "minecraft:beacon",
            "minecraft:glass",
            "restrictions:glassboots",
        ] {
            assert!(!orients_on_placement(block), "{block}");
        }
    }
}
