#!/usr/bin/env bash
# In-game check for Restrictions (Attractor/Pusher).
#
# Slice 2 adds the sweep phase first: the movers move **every** entity in the run, not only
# mobs (upstream's `getEntitiesOfClass(Entity.class, …)`). Two movers stand side by side at
# z=-6 (powered) and z=-8 (unpowered), each with a dropped stack and an experience orb in its
# front run; the powered pair must move west and the unpowered pair must not. SELFTEST=sweep
# inverts the item assertion.
#
# Slice 4 adds the player phase: a player is swept too, but its push is relayed to its own
# client (`PlayerRef::set_velocity`), and a player wearing `restrictions:glassboots` is
# skipped exactly as upstream's client copy skips them (`BaseTileEntity.java:80-98`,
# `GlassBoots.java:33-35`). Three lanes: powered/no boots must pull, powered/glass boots must
# hold, unpowered must hold. SELFTEST=1 inverts the player assertion.
#
# It also proves the content families the parity rule names: every carried block is placed and
# read back (and an unknown id is refused), the loot table and the `#minecraft:needs_stone_tool`
# tag are exercised in survival (wood drops nothing, stone drops exactly one), and every carried
# recipe is crafted from the package's own JSON in a real crafting table (`--offscreen`, because a
# headless client never opens that menu). SELFTEST=recipe inverts the first recipe's result.
#
# The fall-lift phase reads the lifted cow's saved `fall_distance`: an UP-facing mover forces it
# to 1.0 while the cow's vertical velocity is above -0.5 (upstream's clause), so a lift is not
# banked as a fall. SELFTEST=fall inverts that assertion.
#
# Slice 1's lanes (In The End at the feet plane y=65):
#  - a powered Attractor (facing east) must pull the cow in its front run west
#    (its x falls by > 0.4 at some point in the window);
#  - an unpowered Attractor control on a pillar over a void must not move;
#  - a powered Pusher must move its cow the other way (east, into a wall);
#  - a cow outside the signal-15 run (x=20, run is x=1..15) must not move;
#  - box membership (upstream's AABB): a cow whose feet are one block below the
#    run plane (y=64, body reaching into y=65) is pulled, while a cow two blocks
#    down (y=63, box top 64.4) is not — the differential that fails a feet-cell
#    test;
#  - COUNTERFACTUAL=1 leaves the Attractor unpowered and turns that assertion
#    into "the cow stays" (same pillar, same cow, same release);
#  - placement: a player places an Attractor from each side and the block must
#    keep the facing toward the placer, not the template's default north;
#  - the placed facing drives the push: an east-facing Attractor pulls a cow
#    west and a west-facing one on the same cell pulls a cow east;
#  - NEGATIVE=1 skips the player placement and writes facing=north instead, so
#    the same push assertion must fail (proof the scenario can fail).
#
# The scenario is unchanged from the verified 0.1.0 run; only the transport of
# the same code moved (SDK package). It was **not** re-run in the migration:
# this box has no `horizon-launcher`, so there is no game carrying the mod.
#
# Harness facts learned in-game at this pin (c9d474d...):
#  - `NoAI:1b` is not usable for the moving cow: Horizon skips `ai_step`
#    entirely, so a NoAI mob has no gravity and no velocity integration (a
#    cow summoned at y=68 floats). It holds the cow still before power-on,
#    then `/data merge entity {NoAI:0b}` releases it with the power already on.
#  - Idle AI cows stroll. The control/outside cows stand on 1x1 pillars over a
#    deep void (no valid stroll destination), so their x stays fixed.
#  - The volume is a feet-cell test in the block's own y plane, so the movers,
#    the pillars' top faces and the cows' feet are all at y=65.
#  - The pulled cow is dragged off the pillar into a catch pit; AI may wander
#    once it lands, so the assertion uses the minimum x over the window.
set -euo pipefail

CLONE=${CLONE:-$PWD}
PORT=${PORT:-$CLONE}
# Both binaries must come from the build the mod was compiled against: the game the
# launcher built with it (see above) and a matching control client.
CTL=${CTL:?set CTL to a horizon-ctl of the same build as GAME}
GAME=${GAME:?set GAME to the launcher-built horizon-client that has this mod installed}
RES=${RES:-${HORIZON_RES:-/home/adlf/Desktop/horizon/.local/horizon-client/26.3}}
SOCK=${SOCK:-/tmp/opencode/restrictions-e2e.sock}
# Where `ctl screenshot` writes the frame(s) the visual check reads; the hosted
# workflow passes e2e-shots/ and uploads it as a 1-day artifact.
SHOT_DIR=${SHOT_DIR:-$PORT/e2e-shots}
COUNTERFACTUAL=${COUNTERFACTUAL:-0}
NEGATIVE=${NEGATIVE:-0}
# SELFTEST=1 keeps the powered run but asserts the player did NOT move, so
# the run must fail: the counterfactual proving the player assertion can fail.
# SELFTEST=sweep is the older inversion of the sweep item assertion.
# SELFTEST=recipe runs the normal scenario and makes the recipe check expect the
# wrong result, so the run must fail at that assertion instead.
# SELFTEST=fall inverts the fall-lift assertion.
SELFTEST=${SELFTEST:-0}
# Since the SDK format (0.2.0) the blocks, models and data travel **inside the
# package**: there is no `--dev-mod` folder and no embedded-content cache to
# check. GAME must therefore be a game the launcher built with this mod
# installed (`horizon-launcher native-build <port> --instance <i>
# --trust-native-code`); a port-built debug/fast binary from the retired
# `tools/horizon.py` no longer exists.

[ -x "$CTL" ] || { echo "missing horizon-ctl: $CTL" >&2; exit 1; }
[ -x "$GAME" ] || { echo "missing horizon-client: $GAME" >&2; exit 1; }
[ -d "$RES/assets" ] || { echo "missing prepared resources: $RES" >&2; exit 1; }

SCRATCH=$(mktemp -d /tmp/opencode/restrictions-home.XXXXXX)
export HORIZON_HOME=$SCRATCH/game
export HORIZON_LAUNCHER_HOME=$SCRATCH/launcher
export XDG_DATA_HOME=$SCRATCH/data
export XDG_CONFIG_HOME=$SCRATCH/config
export HORIZON_NO_AUDIO=1
mkdir -p "$(dirname "$SOCK")"
rm -f "$SOCK"
mkdir -p "$SHOT_DIR"

ctl() { "$CTL" --socket "$SOCK" "$@"; }
cow_at() { # cow_at Z: the only cow within 1.5 blocks of the lane z (lanes are 5 apart)
    # Strict on purpose: a nearest-cow fallback silently aliases one lane's cow to another's
    # when the one it was looking for is gone, and the lane then "passes" against the wrong
    # animal (this cost a run on 2026-11-21: the Under lane reported the Below cow's x).
    ctl entities 40 cow \
        | jq -r --argjson z "$1" '[.entities[] | select(.type == "minecraft:cow") | select((.pos[2] - $z) | fabs < 1.5)] | .[0].id // ""'
}
cow_x() { # cow_x ID
    ctl entities 40 cow | jq -r --argjson id "$1" '.entities[] | select(.id == $id) | .pos[0]'
}
need() { # need VALUE WHAT
    [ -n "$1" ] && [ "$1" != "null" ] || { echo "FAIL: missing $2" >&2; ctl logs --lines 40 >&2 || true; exit 1; }
}
# min/max accumulators
acc() { awk -v min="$1" -v max="$2" -v x="$3" 'BEGIN { print (x < min) ? x : min, (x > max) ? x : max }'; }

cleanup() {
    local status=$?
    ctl quit >/dev/null 2>&1 || true
    rm -rf "$SCRATCH" 2>/dev/null || true
    # Last line of every run: `check-e2e-logs.py` reads it as the verdict.
    echo "EXIT:$status"
}
# The game flushes after `quit`; let it leave before removing the scratch home.
finish() {
    ctl quit >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        rm -rf "$SCRATCH" 2>/dev/null && return 0
        sleep 0.5
    done
    return 0
}
trap cleanup EXIT

# A headless client never opens a screen, so the crafting-table phase (the last
# one) relaunches with `--offscreen`; every movement lane keeps `--headless`.
MODE=${MODE:---headless}
launch() { # launch WORLD
    rm -f "$SOCK"
    "$CTL" --socket "$SOCK" launch \
        --game "$GAME" --world "$1" --seed 20261102 --creative "$MODE" --wait \
        --resources "$RES" >/dev/null
    ctl wait-ready 120
    ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
    ctl wait 10
    ctl command "execute in minecraft:the_end run fill -8 63 -8 24 63 20 minecraft:stone"
    ctl command "execute in minecraft:the_end run fill -8 64 -8 24 72 20 minecraft:air"
    ctl command "execute in minecraft:the_end run kill @e[type=!player]"
}

echo "== launch in The End (one package: code and content together) =="
cd "$SCRATCH"
launch RestrictionsE2E

echo "== player push: the player in the run is moved through its own client; glass boots skip it =="
# Upstream's client copy (`BaseTileEntity.java:80-98`) is the push a player feels,
# and glass boots skip it (`GlassBoots.java:33-35`). Three lanes on one floor,
# attractors at x=0 facing east, the player standing at x=3.5 in each run:
#   z=-32 powered, no boots  -> pulled west
#   z=-34 powered, boots     -> stays
#   z=-36 unpowered          -> stays
# The server relays the client copy with PlayerRef::set_velocity, so the player is
# read back at its server position (`data get entity @s Pos`).
ctl command "execute in minecraft:the_end run tp @s 0 65 -40"
ctl command "execute in minecraft:the_end run fill -3 64 -40 12 64 -30 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -3 65 -40 12 68 -30 minecraft:air"
for z in -32 -34 -36; do
    ctl command "execute in minecraft:the_end run setblock 0 65 $z restrictions:attractor[facing=east]"
done
ctl wait 5
player_x() { # the @s player's x from the server's saved position
    ctl command "data get entity @s Pos" | jq -r '.chat[0] // ""' \
        | sed 's/.*\[//; s/\].*//' | cut -d, -f1 | tr -d 'dDfF '
}
power_at() { ctl command "execute in minecraft:the_end run setblock -1 65 $1 minecraft:redstone_block"; }
unpower_at() { ctl command "execute in minecraft:the_end run setblock -1 65 $1 minecraft:air"; }
player_lane() { # player_lane Z WANT_MOVED [POWER]
    local z=$1 want=$2 power=${3:-1} before min max x
    ctl command "execute in minecraft:the_end run tp @s 3.5 65 $z"
    ctl wait 10
    before=$(player_x); need "$before" "player x"
    [ "$power" = 1 ] && power_at "$z"
    min=$before; max=$before
    for _ in $(seq 1 8); do
        ctl wait 5
        x=$(player_x); need "$x" "player x in lane $z"
        read -r min max < <(acc "$min" "$max" "$x")
    done
    [ "$power" = 1 ] && unpower_at "$z"
    echo "  player lane z=$z: $before -> ${min}..${max} (power=$power want moved=$want)"
    if [ "$want" = 1 ] && [ "$SELFTEST" = 1 ]; then
        # The inverted assertion: the powered run's player must be asserted NOT to
        # move, so this run fails here with the values that prove the real one bites.
        awk -v b="$before" -v m="$min" 'BEGIN { exit !((b - m) < 0.2) }' \
            || { echo "FAIL: selftest (selftest, must fail): the player in the powered run is asserted not to move (before=$before min=$min)" >&2; ctl logs --lines 40 >&2; exit 1; }
        echo "SELFTEST PASS (unreachable: the flipped player assertion must fail)"
        exit 1
    elif [ "$want" = 1 ]; then
        awk -v b="$before" -v m="$min" 'BEGIN { exit !((b - m) > 0.4) }' \
            || { echo "FAIL: the powered attractor did not pull the player (before=$before min=$min)" >&2; ctl logs --lines 40 >&2; exit 1; }
    else
        awk -v b="$before" -v m="$min" -v M="$max" 'BEGIN { exit !(((b - m) < 0.2) && ((M - b) < 0.2)) }' \
            || { echo "FAIL: the player moved in a lane that must hold it (before=$before window=$min..$max)" >&2; ctl logs --lines 40 >&2; exit 1; }
    fi
    ctl command "execute in minecraft:the_end run tp @s 0 65 -40"
    ctl wait 5
}
player_lane -32 1
ctl command "item replace entity @s armor.feet with restrictions:glassboots"
ctl wait 2
player_lane -34 0
ctl command "item replace entity @s armor.feet with minecraft:air"
ctl wait 2
player_lane -36 0 0
ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
ctl wait 2

echo "== sweep: dropped items and experience orbs, not only mobs (powered z=-6, unpowered z=-8) =="
# The player must stand clear of both runs and, for the orbs, more than the 8-block
# attraction radius from them; the entity query radius (40) still covers both lanes.
ctl command "execute in minecraft:the_end run tp @s 0 65 -13"
# A powered attractor facing east at 0,65,-6 and an unpowered one at 0,65,-8, each with a
# floor at y=64 so a dropped stack and an orb rest with their boxes on the run plane (65).
ctl command "execute in minecraft:the_end run setblock 0 65 -6 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 -8 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run fill 1 64 -6 5 64 -6 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 1 64 -8 5 64 -8 minecraft:stone"
ctl command "execute in minecraft:the_end run summon minecraft:item 3.5 65.0 -5.5 {Item:{id:\"minecraft:cobblestone\",count:1},PickupDelay:32767s}"
ctl command "execute in minecraft:the_end run summon minecraft:item 3.5 65.0 -7.5 {Item:{id:\"minecraft:cobblestone\",count:1},PickupDelay:32767s}"
ctl command "execute in minecraft:the_end run summon minecraft:experience_orb 5.5 65.0 -5.5 {Value:5s,Count:1b}"
ctl command "execute in minecraft:the_end run summon minecraft:experience_orb 5.5 65.0 -7.5 {Value:5s,Count:1b}"
ctl wait 5
# A dropped stack has an id; an experience orb does not (only mobs and items do), so the
# orb is tracked as the one nearest its lane's z, where exactly one orb stands.
item_at() { # item_at Z: the dropped item nearest z=Z
    ctl entities 40 minecraft:item | jq -r --argjson z "$1" \
        '[.entities[] | select(.kind == "item")] | sort_by((.pos[2] - $z) | fabs) | .[0].id'
}
item_x() { # item_x ID
    ctl entities 40 minecraft:item | jq -r --argjson id "$1" \
        '.entities[] | select(.kind == "item" and .id == $id) | .pos[0]'
}
orb_x() { # orb_x Z: the x of the experience orb nearest z=Z
    ctl entities 40 minecraft:experience_orb | jq -r --argjson z "$1" \
        '[.entities[] | select(.kind == "orb")] | sort_by((.pos[2] - $z) | fabs) | .[0].pos[0]'
}
item_id=$(item_at -5.5); need "$item_id" "ItemMe"
item_ctl_id=$(item_at -7.5); need "$item_ctl_id" "ItemControl"
before_item=$(item_x "$item_id"); need "$before_item" "ItemMe x"
before_item_ctl=$(item_x "$item_ctl_id"); need "$before_item_ctl" "ItemControl x"
before_orb=$(orb_x -5.5); need "$before_orb" "OrbMe x"
before_orb_ctl=$(orb_x -7.5); need "$before_orb_ctl" "OrbControl x"
echo "before: ItemMe=$before_item ItemControl=$before_item_ctl OrbMe=$before_orb OrbControl=$before_orb_ctl"
ctl command "execute in minecraft:the_end run setblock -1 65 -6 minecraft:redstone_block"
min_item=$before_item; max_item=$before_item
min_item_ctl=$before_item_ctl; max_item_ctl=$before_item_ctl
min_orb=$before_orb; max_orb=$before_orb
min_orb_ctl=$before_orb_ctl; max_orb_ctl=$before_orb_ctl
for _ in $(seq 1 12); do
    ctl wait 5
    ix=$(item_x "$item_id"); icx=$(item_x "$item_ctl_id")
    ox=$(orb_x -5.5); ocx=$(orb_x -7.5)
    [ -n "$ix" ] || { echo "FAIL: ItemMe disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$icx" ] || { echo "FAIL: ItemControl disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$ox" ] || { echo "FAIL: OrbMe disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$ocx" ] || { echo "FAIL: OrbControl disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    read -r min_item max_item < <(acc "$min_item" "$max_item" "$ix")
    read -r min_item_ctl max_item_ctl < <(acc "$min_item_ctl" "$max_item_ctl" "$icx")
    read -r min_orb max_orb < <(acc "$min_orb" "$max_orb" "$ox")
    read -r min_orb_ctl max_orb_ctl < <(acc "$min_orb_ctl" "$max_orb_ctl" "$ocx")
done
echo "sweep:  ItemMe=${min_item}..${max_item} ItemControl=${min_item_ctl}..${max_item_ctl}"
echo "sweep:  OrbMe=${min_orb}..${max_orb} OrbControl=${min_orb_ctl}..${max_orb_ctl}"
if [ "$SELFTEST" = sweep ]; then
    # The inverted assertion: the powered run's item must be asserted NOT to move, so
    # this run fails at this line with the values that prove the real assertion bites.
    awk -v before="$before_item" -v min="$min_item" 'BEGIN { exit !((before - min) < 0.1) }' \
        || { echo "FAIL: selftest (selftest: must fail): the item in the powered run is asserted not to move (before=$before_item min=$min_item)" >&2; ctl logs --lines 40 >&2; exit 1; }
fi
awk -v before="$before_item" -v min="$min_item" 'BEGIN { exit !((before - min) > 0.4) }' \
    || { echo "FAIL: the powered attractor did not pull the dropped item (before=$before_item min=$min_item)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_orb" -v min="$min_orb" 'BEGIN { exit !((before - min) > 0.4) }' \
    || { echo "FAIL: the powered attractor did not pull the experience orb (before=$before_orb min=$min_orb)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_item_ctl" -v min="$min_item_ctl" -v max="$max_item_ctl" 'BEGIN { exit !((before - min) < 0.2 && (max - before) < 0.2) }' \
    || { echo "FAIL: the unpowered attractor moved the dropped item (before=$before_item_ctl window=$min_item_ctl..$max_item_ctl)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_orb_ctl" -v min="$min_orb_ctl" -v max="$max_orb_ctl" 'BEGIN { exit !((before - min) < 0.2 && (max - before) < 0.2) }' \
    || { echo "FAIL: the unpowered attractor moved the experience orb (before=$before_orb_ctl window=$min_orb_ctl..$max_orb_ctl)" >&2; ctl logs --lines 40 >&2; exit 1; }
# Clear the sweep lanes so the cow lanes below start on their own pillars.
ctl command "execute in minecraft:the_end run kill @e[type=minecraft:item]"
ctl command "execute in minecraft:the_end run kill @e[type=minecraft:experience_orb]"
ctl command "execute in minecraft:the_end run setblock -1 65 -6 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 65 -6 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 65 -8 minecraft:air"
ctl command "execute in minecraft:the_end run fill 1 64 -6 5 64 -6 minecraft:air"
ctl command "execute in minecraft:the_end run fill 1 64 -8 5 64 -8 minecraft:air"
ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
ctl wait 2

echo "== one way: the no-collision block shoves along its facing =="
# Upstream's One Way is `noCollission()` and adds `facing * 0.2` on `entityInside` for every
# entity (`OneWayBlock.java:25-36,41-48`). The block declares an empty movement collision
# (`collision_shapes`), so an entity passes through it and the inside walk hears it; the Part
# queues the push. Two lanes, same x: a stack dropped above each block falls through it, and
# the east-facing lane must end east of where it started while the west-facing lane ends west
# -- the reversed block is the differential (a port that ignored `facing` fails one of them).
ctl command "execute in minecraft:the_end run tp @s 0 65 -46"
ctl command "execute in minecraft:the_end run fill -4 64 -50 8 64 -42 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -4 65 -50 8 70 -42 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 65 -44 restrictions:oneway[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 -48 restrictions:oneway[facing=west]"
ctl wait 3
ctl command "execute in minecraft:the_end run summon minecraft:item 0.5 69.0 -43.5 {Item:{id:\"minecraft:cobblestone\",count:1},PickupDelay:32767s}"
ctl command "execute in minecraft:the_end run summon minecraft:item 0.5 69.0 -47.5 {Item:{id:\"minecraft:cobblestone\",count:1},PickupDelay:32767s}"
ctl wait 3
east_id=$(item_at -43.5); need "$east_id" "OneWayEast"
west_id=$(item_at -47.5); need "$west_id" "OneWayWest"
before_east=$(item_x "$east_id"); need "$before_east" "OneWayEast x"
before_west=$(item_x "$west_id"); need "$before_west" "OneWayWest x"
ctl wait 60
after_east=$(item_x "$east_id"); after_west=$(item_x "$west_id")
[ -n "$after_east" ] || { echo "FAIL: OneWayEast disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
[ -n "$after_west" ] || { echo "FAIL: OneWayWest disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
echo "  oneway: east $before_east -> $after_east (want east); west $before_west -> $after_west (want west, never east)"
if [ "$SELFTEST" = oneway ]; then
    # The inverted assertion: the east lane must be asserted NOT to move east, so this run
    # fails here with the values that prove the real assertion bites.
    awk -v b="$before_east" -v a="$after_east" 'BEGIN { exit !((a - b) < 0.2) }' \
        || { echo "FAIL: selftest (selftest: must fail): the east-facing one-way is asserted not to shove (before=$before_east after=$after_east)" >&2; ctl logs --lines 40 >&2; exit 1; }
fi
awk -v b="$before_east" -v a="$after_east" 'BEGIN { exit !((a - b) > 0.2) }' \
    || { echo "FAIL: the east-facing one-way did not shove the stack east (before=$before_east after=$after_east)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v b="$before_west" -v a="$after_west" 'BEGIN { exit !((a - b) < 0.2) }' \
    || { echo "FAIL: the west-facing one-way shoved the stack east (before=$before_west after=$after_west)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v b="$before_west" -v a="$after_west" 'BEGIN { exit !((b - a) > 0.2) }' \
    || { echo "FAIL: the west-facing one-way did not shove the stack west (before=$before_west after=$after_west)" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run kill @e[type=minecraft:item]"
ctl command "execute in minecraft:the_end run setblock 0 65 -44 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 65 -48 minecraft:air"
ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
ctl wait 2

echo "== blocks: place and read back every carried block; break in SURVIVAL for the loot table and the stone-tool tag =="
# Vanilla 26.3 refuses an unknown content id with a chat line, so that assertion reads the
# parsed reply, not an exit code (`ctl command` answers ok:true either way).
unknown=$(ctl command "execute in minecraft:the_end run setblock 1 65 -12 restrictions:no_such_block" | jq -r '.chat[0] // ""')
echo "  unknown id refused with: $unknown"
case "$unknown" in
    *"Unknown block type 'restrictions:no_such_block'"*) ;;
    *) echo "FAIL: an unknown block id was not refused: $unknown" >&2; ctl logs --lines 40 >&2; exit 1;;
esac
# The one-way pair is placed and read back (the wall is still inert: see notes.md Gaps;
# the One Way push has its own phase above).
ctl command "execute in minecraft:the_end run fill 1 63 -14 6 63 -10 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 1 64 -14 6 68 -10 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 2 64 -12 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 3 64 -12 restrictions:oneway[facing=up]"
ctl command "execute in minecraft:the_end run setblock 4 64 -12 restrictions:oneway_wall[facing=south]"
oneway_state=$(ctl block 3 64 -12 | jq -r '.state // ""')
wall_state=$(ctl block 4 64 -12 | jq -r '.state // ""')
echo "  placed: oneway=$oneway_state oneway_wall=$wall_state"
[ "$oneway_state" = "restrictions:oneway[facing=up]" ] \
    || { echo "FAIL: oneway read back as '$oneway_state'" >&2; ctl logs --lines 40 >&2; exit 1; }
[ "$wall_state" = "restrictions:oneway_wall[facing=south]" ] \
    || { echo "FAIL: oneway_wall read back as '$wall_state'" >&2; ctl logs --lines 40 >&2; exit 1; }
# The loot table, in survival: a pickaxe break drops exactly one of the block, and so does a
# bare hand (the blocks declare `requires_tool: false`). The drop is read out of the **inventory**
# after the player stands on the broken cell, so the assertion does not depend on where the item
# entity drifted. Vanilla stone broken with the same pickaxe is the differential — it drops
# `minecraft:cobblestone`, so the readout is not fixed on the port's item. The
# `#minecraft:needs_stone_tool` data the jar also declares has no tier gate at this pin (a wooden
# pickaxe drops it too), recorded in the coverage table.
break_block() { # break_block X Y Z: prints the block left there
    ctl look-at-block "$1" "$2" "$3" up >/dev/null
    ctl wait 4 >/dev/null
    ctl break "$1" "$2" "$3" --timeout 40 >/dev/null \
        || { echo "FAIL: could not break $1,$2,$3" >&2; ctl logs --lines 40 >&2; exit 1; }
    ctl wait 5 >/dev/null
    ctl block "$1" "$2" "$3" | jq -r '.block // ""'
}
near_items() { # near_items: the dropped item ids within 12 blocks, for the log
    ctl entities 12 minecraft:item | jq -c '[.entities[] | .item.item]'
}
drop_count() { # drop_count ITEM X Z: how many of ITEM that break produced, wherever it is now
    # The drop may already be in the inventory (the player stood next to the break) or still on
    # the ground; both prove the loot table produced it, so count the ground first and fall back
    # to a pickup on the broken cell.
    local n
    n=$(ctl entities 12 minecraft:item | jq --arg i "$1" '[.entities[] | select(.item.item == $i) | .item.count] | add // 0')
    if [ "${n:-0}" -eq 0 ]; then
        ctl tp "$2.5" 64 "$3.5" >/dev/null
        ctl wait 12 >/dev/null
        n=$(ctl inventory | jq -r --arg i "$1" '.counts[$i] // 0')
    fi
    echo "$n"
}
ctl command "execute in minecraft:the_end run tp @s 2.5 64 -10"
ctl command "gamemode survival @s"
ctl command "clear @s"
ctl command "give @s minecraft:stone_pickaxe 1"
ctl wait 3
ctl select minecraft:stone_pickaxe
left=$(break_block 2 64 -12)
echo "  stone pickaxe on the attractor: block=$left items=$(near_items)"
[ "$left" = "minecraft:air" ] \
    || { echo "FAIL: the attractor was not broken (block=$left)" >&2; ctl logs --lines 40 >&2; exit 1; }
made=$(drop_count restrictions:attractor 2 -12)
echo "  the pickaxe break put $made restrictions:attractor in the inventory (want 1)"
[ "${made:-0}" -eq 1 ] \
    || { echo "FAIL: a pickaxe break left $made restrictions:attractor in the inventory, expected 1" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run setblock 2 64 -12 restrictions:pusher[facing=east]"
ctl command "clear @s"
ctl wait 3
left=$(break_block 2 64 -12)
echo "  bare hand on the pusher: block=$left items=$(near_items)"
[ "$left" = "minecraft:air" ] \
    || { echo "FAIL: the pusher was not broken by hand (block=$left)" >&2; ctl logs --lines 40 >&2; exit 1; }
made=$(drop_count restrictions:pusher 2 -12)
echo "  the bare-hand break put $made restrictions:pusher in the inventory (want 1)"
[ "${made:-0}" -eq 1 ] \
    || { echo "FAIL: a bare-hand break left $made restrictions:pusher in the inventory, expected 1 (requires_tool=false)" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run setblock 5 64 -12 minecraft:stone"
ctl command "clear @s"
ctl command "give @s minecraft:stone_pickaxe 1"
ctl wait 3
ctl select minecraft:stone_pickaxe
left=$(break_block 5 64 -12)
echo "  stone pickaxe on vanilla stone: block=$left items=$(near_items)"
[ "$left" = "minecraft:air" ] \
    || { echo "FAIL: the vanilla differential was not broken (block=$left)" >&2; ctl logs --lines 40 >&2; exit 1; }
made=$(drop_count minecraft:cobblestone 5 -12)
echo "  the vanilla break put $made minecraft:cobblestone in the inventory (want 1)"
[ "${made:-0}" -eq 1 ] \
    || { echo "FAIL: the vanilla differential left $made minecraft:cobblestone, expected 1" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "clear @s"
ctl command "gamemode creative @s"
ctl command "execute in minecraft:the_end run kill @e[type=minecraft:item]"
# Back to the arena: the loot lanes moved the player to z=-12, and `ctl entities` only sees 40
# blocks around the player (the Under cow is ~35 from the arena centre, ~41 from the loot lanes).
ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
ctl wait 2

echo "== attractor facing east at 0,65,0; pusher at 0,65,5; pillars at x=3 (z 0,10) and x=20 (z 16) =="
# Pull lane: a catch floor only when powered; the pillar stands over it.
if [ "$COUNTERFACTUAL" = 0 ]; then
    ctl command "execute in minecraft:the_end run fill 1 62 -2 6 62 2 minecraft:stone"
fi
ctl command "execute in minecraft:the_end run fill 1 63 -2 6 64 2 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 3 64 0 minecraft:stone"
# Control / outside: 1x1 pillars over a deep void (no stroll destination).
ctl command "execute in minecraft:the_end run fill 1 30 8 6 64 12 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 3 64 10 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 18 30 14 22 64 18 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 20 64 16 minecraft:stone"
# Pusher platform and catch wall.
ctl command "execute in minecraft:the_end run fill 1 64 3 11 64 7 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 12 65 2 12 66 8 minecraft:stone"

# Box-membership lanes (z=22 and z=28), both attractors powered, both cows
# held NoAI until the power is on, only their y differs:
#  - Below: feet at y=64, one block under the run plane (y=65). The body
#    reaches into the run, so upstream's AABB intersection must pull it; a
#    feet-cell test would not. 1x1 pillar over a catch pit, as the pull lane.
#  - Under: feet at y=63, two blocks down (box tops out at 64.4). Must not move, so it
#    stands in a 1x1 shaft: an idle AI cow on a bare 1x1 pillar has strolled off it.
ctl command "execute in minecraft:the_end run fill 1 62 20 6 62 24 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 1 63 20 6 64 24 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 3 63 22 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 1 30 26 6 64 30 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 3 62 28 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 2 63 27 4 64 29 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 3 63 28 3 64 28 minecraft:air"

ctl command "execute in minecraft:the_end run setblock 0 65 0 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 5 restrictions:pusher[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 10 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 16 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 22 restrictions:attractor[facing=east]"
ctl command "execute in minecraft:the_end run setblock 0 65 28 restrictions:attractor[facing=east]"

# PullMe and PushMe are held NoAI so they cannot stroll before the power is on
# (a cow that walks off the pusher platform's west edge falls to the y=63 floor
# and leaves the run plane, which no push can then reach).
ctl command "execute in minecraft:the_end run summon minecraft:cow 3.5 65 0.5 {NoAI:1b,Tags:[\"pull\"]}"
ctl command "execute in minecraft:the_end run summon minecraft:cow 3.5 65 5.5 {NoAI:1b,Tags:[\"push\"]}"
ctl command "execute in minecraft:the_end run summon minecraft:cow 3.5 65 10.5"
ctl command "execute in minecraft:the_end run summon minecraft:cow 20.5 65 16.5"
ctl command "execute in minecraft:the_end run summon minecraft:cow 3.5 64 22.5 {NoAI:1b,Tags:[\"below\"]}"
ctl command "execute in minecraft:the_end run summon minecraft:cow 3.5 63 28.5 {NoAI:1b,Tags:[\"under\"]}"
ctl wait 5

pull_id=$(cow_at 0.5); need "$pull_id" "PullMe"
push_id=$(cow_at 5.5); need "$push_id" "PushMe"
control_id=$(cow_at 10.5); need "$control_id" "Control"
outside_id=$(cow_at 16.5); need "$outside_id" "Outside"
below_id=$(cow_at 22.5); need "$below_id" "Below"
under_id=$(cow_at 28.5); need "$under_id" "Under"
before_pull=$(cow_x "$pull_id"); need "$before_pull" "PullMe x"
before_push=$(cow_x "$push_id"); need "$before_push" "PushMe x"
before_control=$(cow_x "$control_id"); need "$before_control" "Control x"
before_outside=$(cow_x "$outside_id"); need "$before_outside" "Outside x"
before_below=$(cow_x "$below_id"); need "$before_below" "Below x"
before_under=$(cow_x "$under_id"); need "$before_under" "Under x"
echo "before: PullMe=$before_pull Control=$before_control PushMe=$before_push Outside=$before_outside Below=$before_below Under=$before_under"

if [ "$COUNTERFACTUAL" = 0 ]; then
    ctl command "execute in minecraft:the_end run setblock -1 65 0 minecraft:redstone_block"
else
    echo "(counterfactual: the attractor is unpowered)"
fi
ctl command "execute in minecraft:the_end run setblock -1 65 5 minecraft:redstone_block"
ctl command "execute in minecraft:the_end run setblock -1 65 16 minecraft:redstone_block"
ctl command "execute in minecraft:the_end run setblock -1 65 22 minecraft:redstone_block"
ctl command "execute in minecraft:the_end run setblock -1 65 28 minecraft:redstone_block"
ctl command "data merge entity @e[tag=pull,limit=1] {NoAI:0b}"
ctl command "data merge entity @e[tag=push,limit=1] {NoAI:0b}"
ctl command "data merge entity @e[tag=below,limit=1] {NoAI:0b}"
ctl command "data merge entity @e[tag=under,limit=1] {NoAI:0b}"

min_pull=$before_pull; max_pull=$before_pull
max_push=$before_push
min_control=$before_control; max_control=$before_control
min_outside=$before_outside; max_outside=$before_outside
min_below=$before_below; max_below=$before_below
min_under=$before_under; max_under=$before_under
for _ in $(seq 1 12); do
    ctl wait 5
    reply=$(ctl entities 40 cow)
    px=$(jq -r --argjson id "$pull_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    qx=$(jq -r --argjson id "$push_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    cx=$(jq -r --argjson id "$control_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    ox=$(jq -r --argjson id "$outside_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    bx=$(jq -r --argjson id "$below_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    ux=$(jq -r --argjson id "$under_id" '[.entities[] | select(.id == $id) | .pos[0]] | first // ""' <<<"$reply")
    [ -n "$px" ] || { echo "FAIL: PullMe disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$qx" ] || { echo "FAIL: PushMe disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$cx" ] || { echo "FAIL: Control disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$ox" ] || { echo "FAIL: Outside disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$bx" ] || { echo "FAIL: Below disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    [ -n "$ux" ] || { echo "FAIL: Under disappeared during the run" >&2; ctl logs --lines 40 >&2; exit 1; }
    read -r min_pull max_pull < <(acc "$min_pull" "$max_pull" "$px")
    read -r _ max_push < <(acc "$max_push" "$max_push" "$qx")
    read -r min_control max_control < <(acc "$min_control" "$max_control" "$cx")
    read -r min_outside max_outside < <(acc "$min_outside" "$max_outside" "$ox")
    read -r min_below max_below < <(acc "$min_below" "$max_below" "$bx")
    read -r min_under max_under < <(acc "$min_under" "$max_under" "$ux")
done
after_pull=$(cow_x "$pull_id"); after_push=$(cow_x "$push_id")
echo "after:  PullMe=$after_pull Control=${min_control}..${max_control} PushMe=$after_push Outside=${min_outside}..${max_outside}"
echo "box:    Below=${min_below}..${max_below} Under=${min_under}..${max_under}"
echo "pull window: PullMe=${min_pull}..${max_pull}; push max: $max_push"
echo "block:  $(ctl block 0 65 0)"

if [ "$COUNTERFACTUAL" = 0 ] && [ "$SELFTEST" = 1 ]; then
    awk -v before="$before_pull" -v min="$min_pull" 'BEGIN { exit !((before - min) < 0.1) }' \
        || { echo "FAIL: selftest (selftest, must fail): the powered attractor's pull is asserted absent (before=$before_pull min=$min_pull)" >&2; ctl logs --lines 40 >&2; exit 1; }
    echo "SELFTEST PASS (unreachable: the flipped assertion above must fail)"
    exit 1
elif [ "$COUNTERFACTUAL" = 0 ]; then
    awk -v before="$before_pull" -v min="$min_pull" 'BEGIN { exit !(before - min > 0.4) }' \
        || { echo "FAIL: the powered attractor did not pull the cow (before=$before_pull min=$min_pull)" >&2; ctl logs --lines 40 >&2; exit 1; }
else
    awk -v before="$before_pull" -v min="$min_pull" -v max="$max_pull" 'BEGIN { exit !((before - min) < 0.1 && (max - before) < 0.1) }' \
        || { echo "FAIL: the unpowered attractor moved the cow (before=$before_pull window=$min_pull..$max_pull)" >&2; ctl logs --lines 40 >&2; exit 1; }
    finish
    echo "COUNTERFACTUAL PASS: the unpowered attractor left the cow in place"
    exit 0
fi

awk -v before="$before_control" -v min="$min_control" -v max="$max_control" 'BEGIN { exit !((before - min) < 0.2 && (max - before) < 0.2) }' \
    || { echo "FAIL: the control cow (unpowered attractor) moved (before=$before_control window=$min_control..$max_control)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_push" -v max="$max_push" 'BEGIN { exit !(max - before > 0.4) }' \
    || { echo "FAIL: the pusher did not push the cow away (before=$before_push max=$max_push)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_outside" -v min="$min_outside" -v max="$max_outside" 'BEGIN { exit !((before - min) < 0.2 && (max - before) < 0.2) }' \
    || { echo "FAIL: the cow outside the run moved (before=$before_outside window=$min_outside..$max_outside)" >&2; ctl logs --lines 40 >&2; exit 1; }
# Upstream intersects the entity's box with the run: a cow whose feet are one
# block below the run plane is still pulled (its body reaches into the run),
# while a cow two blocks down (box top 64.4) is not. Same power, same facing,
# same NoAI release: only the y differs, so a feet-cell test fails the first.
awk -v before="$before_below" -v min="$min_below" 'BEGIN { exit !(before - min > 0.4) }' \
    || { echo "FAIL: the cow one block below the run was not pulled (before=$before_below window=$min_below..$max_below)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v before="$before_under" -v min="$min_under" -v max="$max_under" 'BEGIN { exit !((before - min) < 0.2 && (max - before) < 0.2) }' \
    || { echo "FAIL: the cow two blocks below the run moved (before=$before_under window=$min_under..$max_under)" >&2; ctl logs --lines 40 >&2; exit 1; }

echo "== fall lift: an up-facing mover stamps fall distance while it lifts =="
# Upstream `BaseTileEntity.java:73-75`: after the push, an UP-facing mover forces
# `fallDistance = 1.0` while the pushed entity's vertical velocity is above -0.5, so a lift
# is not banked as a fall. Two identical shafts: a powered up-facing pusher with a cow it
# lifts (`lift`) and an unpowered twin (`stay`). Their saved `fall_distance` NBT is read
# after the same window: 1.0d for the lifted cow, 0.0d for the control. SELFTEST=fall
# asserts the stamp is absent on the lifted cow, so it must fail.
ctl command "execute in minecraft:the_end run tp @s 0 65 -20"
ctl command "execute in minecraft:the_end run fill -2 65 -26 2 90 -22 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -1 65 -25 1 90 -23 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 64 -24 restrictions:pusher[facing=up]"
ctl command "execute in minecraft:the_end run fill 4 65 -26 8 90 -22 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 5 65 -25 7 90 -23 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 6 64 -24 restrictions:pusher[facing=up]"
ctl command "execute in minecraft:the_end run summon minecraft:cow 0.5 65 -23.5 {NoAI:1b,Tags:[\"lift\"]}"
ctl command "execute in minecraft:the_end run summon minecraft:cow 6.5 65 -23.5 {NoAI:1b,Tags:[\"stay\"]}"
ctl wait 5
fall_value() { # fall_value TAG: the cow's saved fall_distance as a bare number
    ctl command "data get entity @e[tag=$1,limit=1] fall_distance" \
        | jq -r '.chat[0] // ""' \
        | awk '{ v=$NF; sub(/[dDfF]$/, "", v); print v }'
}
fall_before=$(fall_value lift)
ctl command "execute in minecraft:the_end run setblock 1 64 -24 minecraft:redstone_block"
ctl command "data merge entity @e[tag=lift,limit=1] {NoAI:0b}"
ctl wait 30
fall_powered=$(fall_value lift)
fall_control=$(fall_value stay)
echo "  fall: before=$fall_before powered=$fall_powered control=$fall_control (want 1.0 lifted, 0.0 control)"
for v in "$fall_powered" "$fall_control"; do
    case "$v" in
        ''|*[!0-9.eE+-]*) echo "FAIL: no numeric fall_distance readout (got '$v')" >&2; ctl logs --lines 40 >&2; exit 1;;
    esac
done
if [ "$SELFTEST" = fall ]; then
    awk -v v="$fall_powered" 'BEGIN { exit !(v < 0.9 || v > 1.1) }' \
        || { echo "FAIL: selftest (selftest: must fail): the up-facing mover is asserted not to stamp fall distance (powered=$fall_powered)" >&2; ctl logs --lines 40 >&2; exit 1; }
fi
awk -v v="$fall_powered" 'BEGIN { exit !(v > 0.9 && v < 1.1) }' \
    || { echo "FAIL: an up-facing pusher did not stamp fall distance 1.0 while lifting (before=$fall_before powered=$fall_powered)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v v="$fall_control" 'BEGIN { exit !(v > -0.1 && v < 0.1) }' \
    || { echo "FAIL: the unpowered twin stamped fall distance (control=$fall_control)" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run setblock 1 64 -24 minecraft:air"
ctl command "execute in minecraft:the_end run kill @e[tag=lift]"
ctl command "execute in minecraft:the_end run kill @e[tag=stay]"
ctl wait 2

echo "== one way fall: an up-facing pass stamps exactly 1.0 =="
# Upstream `OneWayBlock.java:46-48` forces `fallDistance = 1.0` after the shove while the
# entity rises (the movers' clause, same -0.5 bound). The inside write vocabulary has
# `ResetFallDistance` (0.0) only, so the port applies the exact value at the entity's tick
# post. A walled 1x1 shaft pins a chicken inside the block (floor 64, One Way 65, ceiling
# 66), so every tick ends stamped; the east-facing twin in the same shaft is the
# differential: same entity, same enclosure, no upward clause. SELFTEST=onewayfall
# asserts the up lane is NOT 1.0, so it must fail.
ctl command "execute in minecraft:the_end run tp @s 0 65 -64"
ctl command "execute in minecraft:the_end run fill 8 64 -62 16 68 -58 minecraft:stone"
ctl command "execute in minecraft:the_end run setblock 10 65 -60 restrictions:oneway[facing=up]"
ctl command "execute in minecraft:the_end run setblock 14 65 -60 restrictions:oneway[facing=east]"
ctl wait 2
ctl command "execute in minecraft:the_end run summon minecraft:chicken 10.5 65 -59.5 {Tags:[\"stamp\"]}"
ctl command "execute in minecraft:the_end run summon minecraft:chicken 14.5 65 -59.5 {Tags:[\"stampctl\"]}"
ctl wait 30
stamp_up=$(fall_value stamp)
stamp_ctl=$(fall_value stampctl)
echo "  oneway fall: up=$stamp_up control=$stamp_ctl (want 1.0 up, 0.0 control)"
for v in "$stamp_up" "$stamp_ctl"; do
    case "$v" in
        ''|*[!0-9.eE+-]*) echo "FAIL: no numeric fall_distance readout (got '$v')" >&2; ctl logs --lines 40 >&2; exit 1;;
    esac
done
if [ "$SELFTEST" = onewayfall ]; then
    # The inverted assertion: the up-facing pass must be asserted NOT to stamp 1.0, so
    # this run fails here with the value that proves the real assertion bites.
    awk -v v="$stamp_up" 'BEGIN { exit !(v > 0.9 && v < 1.1) }' \
        || { echo "FAIL: selftest (selftest: must fail): the up-facing one-way is asserted not to stamp fall distance (up=$stamp_up)" >&2; ctl logs --lines 40 >&2; exit 1; }
fi
awk -v v="$stamp_up" 'BEGIN { exit !(v > 0.9 && v < 1.1) }' \
    || { echo "FAIL: the up-facing one-way did not stamp fall distance 1.0 (up=$stamp_up)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v v="$stamp_ctl" 'BEGIN { exit !(v > -0.1 && v < 0.1) }' \
    || { echo "FAIL: the east-facing twin stamped fall distance (control=$stamp_ctl)" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run kill @e[tag=stamp]"
ctl command "execute in minecraft:the_end run kill @e[tag=stampctl]"
ctl wait 2

echo "== one way boots: a player wearing Glass Boots is not shoved =="
# Upstream's client copy pushes players only and skips a player wearing
# `restrictions:glassboots` (`OneWayBlock.java:49-57`). The inside callback cannot read
# equipment, so the port records each player's feet slot every tick and the callback looks
# it up. Same corridor, same spot, bare then booted: the bare lane must gain east
# displacement, the boots lane must hold. A corridor (not one block) keeps the bare player
# inside a shoving block for the whole window. SELFTEST=boots asserts the boots lane IS
# shoved, so it must fail.
ctl command "execute in minecraft:the_end run tp @s 0 65 -70"
ctl command "execute in minecraft:the_end run fill -2 64 -71 20 64 -69 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -2 65 -71 20 68 -69 minecraft:air"
for x in $(seq 0 8); do
    ctl command "execute in minecraft:the_end run setblock $x 65 -70 restrictions:oneway[facing=east]"
done
ctl command "item replace entity @s armor.feet with minecraft:air"
ctl command "execute in minecraft:the_end run tp @s 0.5 65 -69.5"
ctl wait 2
bare_before=$(player_x)
ctl wait 30
bare_after=$(player_x)
ctl command "item replace entity @s armor.feet with restrictions:glassboots"
ctl wait 2
ctl command "execute in minecraft:the_end run tp @s 0.5 65 -69.5"
ctl wait 20
boots_before=$(player_x)
ctl wait 30
boots_after=$(player_x)
ctl command "item replace entity @s armor.feet with minecraft:air"
echo "  oneway boots: bare $bare_before -> $bare_after; boots $boots_before -> $boots_after"
if [ "$SELFTEST" = boots ]; then
    # The inverted assertion: the boots lane must be asserted to move, so this run
    # fails here with the values that prove the real assertion bites.
    awk -v b="$boots_before" -v a="$boots_after" 'BEGIN { exit !((a - b) > 0.2) }' \
        || { echo "FAIL: selftest (selftest: must fail): the Glass Boots player is asserted to be shoved (before=$boots_before after=$boots_after)" >&2; ctl logs --lines 40 >&2; exit 1; }
fi
awk -v b="$bare_before" -v a="$bare_after" 'BEGIN { exit !((a - b) > 0.2) }' \
    || { echo "FAIL: the east-facing one-way did not shove the bare player (before=$bare_before after=$bare_after)" >&2; ctl logs --lines 40 >&2; exit 1; }
awk -v b="$boots_before" -v a="$boots_after" 'BEGIN { exit !(((a - b) < 0.1) && ((b - a) < 0.1)) }' \
    || { echo "FAIL: the Glass Boots player was shoved by the one-way (before=$boots_before after=$boots_after)" >&2; ctl logs --lines 40 >&2; exit 1; }
ctl command "execute in minecraft:the_end run tp @s 0 65 -6"
ctl wait 2

echo "== placement: the block keeps the placer's horizontal facing =="
# A wide floor south of the push lanes. The player stands on the side the
# block must face; `place` aims at the floor block under the target, so the
# placement yaw is the player-to-target direction and the block faces the
# player (upstream `OrientationTools.getFacingFromEntity`'s fallback).
ctl command "execute in minecraft:the_end run fill -12 63 24 24 63 44 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -12 64 24 24 72 44 minecraft:air"
ctl command "execute in minecraft:the_end run kill @e[type=minecraft:cow]"
# The push lane at z=36 is a 1x1 rig over a catch floor: the cow cannot stroll
# to mask the pull, and the placed block still sits on its own support. The
# table placements at z=30 stay on the wide floor.
ctl command "execute in minecraft:the_end run fill -8 58 34 8 58 38 minecraft:stone"
ctl command "execute in minecraft:the_end run fill -8 59 34 8 64 38 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 0 63 36 minecraft:stone"
ctl command "execute in minecraft:the_end run setblock 2 63 36 minecraft:stone"
ctl command "execute in minecraft:the_end run setblock -3 63 36 minecraft:stone"
ctl command "clear @s"
ctl command "give @s restrictions:attractor 64"

place_at() { # place_at X Z PLAYER_X PLAYER_Z WANT
    local tx=$1 tz=$2 px=$3 pz=$4 want=$5 reply got
    ctl tp "$px" 64 "$pz"
    # `ctl place` aims the client, but the placement hook reads the server's
    # player yaw: aim at the support face under the target and let a few ticks
    # carry that rotation to the server before clicking (the allthetweaks
    # placement e2e's proven sequence).
    ctl look-at-block "$tx" 63 "$tz" up >/dev/null \
        || { echo "FAIL: cannot look at the support under $tx,63,$tz" >&2; ctl logs --lines 40 >&2; exit 1; }
    ctl wait 6
    if [ "$NEGATIVE" = 0 ]; then
        reply=$(ctl place "$tx" 64 "$tz" --item restrictions:attractor 2>&1) \
            || { echo "FAIL: place $tx 64 $tz from ($px,$pz): $reply" >&2; ctl logs --lines 40 >&2; exit 1; }
        ctl wait 3
    else
        # Counterfactual: the template's default facing, as placement left it
        # before this gap was closed. The exact-state check is skipped so the
        # push assertion below is the one that has to fail.
        ctl command "execute in minecraft:the_end run setblock $tx 64 $tz restrictions:attractor[facing=north]"
    fi
    got=$(ctl block "$tx" 64 "$tz" | jq -r '.state // ""')
    echo "  placed ($tx,64,$tz) from ($px,$pz): $got (want facing=$want)"
    if [ "$NEGATIVE" = 0 ]; then
        [ "$got" = "restrictions:attractor[facing=$want]" ] \
            || { echo "FAIL: placement facing $got, want facing=$want" >&2; ctl logs --lines 40 >&2; exit 1; }
    fi
}

pull_with() { # pull_with PLAYER_X WANT COW_X POWER_X
    local px=$1 want=$2 cowx=$3 powerx=$4 id before x min max
    place_at 0 36 "$px" 36.5 "$want"
    ctl command "execute in minecraft:the_end run setblock $powerx 64 36 minecraft:redstone_block"
    ctl tp 0 64 43
    ctl wait 2
    ctl command "execute in minecraft:the_end run summon minecraft:cow $cowx 64 36.5 {NoAI:1b}"
    ctl wait 5
    id=$(cow_at 36.5); need "$id" "placement cow"
    before=$(cow_x "$id"); need "$before" "placement cow x"
    ctl command "data merge entity @e[type=minecraft:cow,limit=1] {NoAI:0b}"
    min=$before; max=$before
    for _ in $(seq 1 12); do
        ctl wait 5
        x=$(cow_x "$id")
        [ -n "$x" ] || { echo "FAIL: placement cow disappeared" >&2; ctl logs --lines 40 >&2; exit 1; }
        read -r min max < <(acc "$min" "$max" "$x")
    done
    echo "  pull facing=$want: cow x $before -> ${min}..${max}"
    if [ "$want" = east ]; then
        awk -v before="$before" -v min="$min" 'BEGIN { exit !(before - min > 0.4) }' \
            || { echo "FAIL: the east-facing attractor did not pull the cow west (before=$before min=$min)" >&2; ctl logs --lines 40 >&2; exit 1; }
    else
        awk -v before="$before" -v max="$max" 'BEGIN { exit !(max - before > 0.4) }' \
            || { echo "FAIL: the west-facing attractor did not pull the cow east (before=$before max=$max)" >&2; ctl logs --lines 40 >&2; exit 1; }
    fi
    ctl command "execute in minecraft:the_end run kill @e[type=minecraft:cow]"
    ctl command "execute in minecraft:the_end run setblock $powerx 64 36 minecraft:air"
    ctl command "execute in minecraft:the_end run setblock 0 64 36 minecraft:air"
    ctl wait 2
}

# Same cell, opposite placed facings: the cows are pulled in opposite world
# directions. With the default facing=north neither cow is in the front run.
pull_with 2.5 east 2.5 -1
pull_with -2.5 west -2.5 1

# Read the facing back for all four horizontal placements.
place_at 0 30 0.5 32.5 south
place_at 6 30 6.5 27.5 north
place_at 12 30 14.5 30.5 east
place_at 18 30 15.5 30.5 west

echo "== recipes: every carried recipe crafts against its declared pattern =="
# The recipe phase reads the delivered package. The hosted workflow builds it on the
# runner when this root file is absent (BUILD_PACKAGE_IF_MISSING), so the check is explicit.
[ -f "$PORT/restrictions.hmod" ] || { echo "FAIL: missing delivered package $PORT/restrictions.hmod" >&2; exit 1; }
# The five carried recipes are read out of the delivered package by the helper, so
# this phase cannot drift from the data the package ships: each pattern is placed in
# a real crafting table, the result id and count are asserted, and the ingredients
# must be consumed with the grid left empty. SELFTEST=recipe expects the wrong
# result and must FAIL (proof the recipe assertion can fail).
#
# A headless client never opens a crafting-table menu, so this phase is its own
# `--offscreen` launch (the pattern `pocketstorage` and `chisel` use).
ctl quit >/dev/null 2>&1 || true
rm -f "$SOCK"
sleep 3
MODE=--offscreen launch RestrictionsRecipes
ctl command "execute in minecraft:the_end run fill 13 63 28 17 63 32 minecraft:stone"
ctl command "execute in minecraft:the_end run fill 13 64 28 17 66 32 minecraft:air"
ctl command "execute in minecraft:the_end run setblock 14 64 28 minecraft:crafting_table"
ctl tp 15.5 64 30
# `ctl interact X Y Z` takes the block's coordinates (it does not read the crosshair), so no
# aim step is needed here; the helper clicks the table itself. Let the tp settle first.
ctl wait 6 || { echo "FAIL: the wait before the recipe check failed" >&2; exit 1; }
if [ "$SELFTEST" = recipe ]; then
    SHOT_DIR="$SHOT_DIR" SELFTEST=1 python3 "$PORT/tools/craft_recipes.py" "$SOCK" "$CTL" 14 64 28 "$PORT/restrictions.hmod"
else
    SHOT_DIR="$SHOT_DIR" python3 "$PORT/tools/craft_recipes.py" "$SOCK" "$CTL" 14 64 28 "$PORT/restrictions.hmod"
fi
ctl command "execute in minecraft:the_end run setblock 14 64 28 minecraft:air"

finish
echo "PASS: the sweep moved a dropped item and an experience orb while the unpowered control stayed; the player was pulled in the powered run while glass boots and the unpowered twin held it; a non-colliding one-way block shoved a stack along its facing in both directions; every carried block was placed and read back and an unknown id refused; both mover loot tables dropped one on a pickaxe break and one by hand (counted on the ground or in the inventory) and vanilla stone dropped cobblestone; an up-facing pusher stamped fall distance 1.0 on the cow it lifted; every carried recipe crafted its declared result and consumed its ingredients; powered attractor pulled, unpowered stayed, pusher pushed away, outside control stayed; the box test pulled the cow one block below the run and left the one two blocks below; placement facings kept and the placed facing drove the pull"
