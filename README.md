# Restrictions for Horizon

A port of [Restrictions 1.21-7.0.3](https://github.com/McJtyMods/Restrictions) (McJty, MIT) to
Horizon 26.3, as one native `.hmod`: the carried blocks, models, textures, language, recipes and
loot are in `assets/` and `data/`, and the behaviour is in `src/`.

## What is implemented

- **Attractor** and **Pusher**: the cells in front of the block, `pos + facing*1 …
  pos + facing*signal` (its own cell excluded), where `signal` is the strongest neighbouring
  redstone signal (0 = off). Each server tick, **every entity** whose bounding box meets that run
  gets a velocity impulse along the facing — a mob, a dropped stack, an arrow, a boat, an
  experience orb, and a player, whose push is relayed to its own client
  (`PlayerRef::set_velocity`) and skipped only while it wears `restrictions:glassboots`, as
  upstream's client copy is: **−0.1** blocks/tick for the attractor (toward the block) and
  **+0.1** for the pusher (away). No line-of-sight test (upstream has none).
- **One Way**: a non-colliding block (its movement collision is declared empty while
  the glass outline stays) that shoves every entity inside it along its facing by
  **+0.2** blocks/tick, twice the Pusher, skipping a player that wears
  `restrictions:glassboots` as upstream's client copy does (the inside callback cannot
  read equipment, so each player's feet slot is recorded every tick and looked up);
  facing UP it also stamps the exact fall value **1.0** while the post-push vertical
  velocity is above −0.5 (the inside vocabulary has no set-fall-distance write, so the
  server applies it at the entity's own tick post). Its push is heard in
  `BlockPart::entity_inside` and queued as `EntityWrite::Push`.
- The two movers own block entity types (`restrictions:attractor`, `restrictions:pusher`) and
  tick through their Part; the facing comes from the block's `facing` property, the level from
  the level in place.
- All four carried blocks (`attractor`, `pusher`, `oneway`, `oneway_wall`) take the placer's
  horizontal facing when placed, as McJtyLib's `BaseBlock` does.
- Nothing carried is dropped: the four blocks, the Glass Boots item, the creative tab, the
  recipes (with the `c:` tags they reference), the loot tables, the advancements and both
  language files are inside the package.

## Not yet ported (the gaps)

- **One Way Wall**: its collision depends on the entity's velocity (and the Glass Boots
  hide it from a player), and the pin's collision tables select by entity class only
  (`collision_context_shapes`: item/player/living/other), never by velocity.
- The client half: the redstone level is not synced to a client copy, Glass Boots
  suppress only the push, and the client's One Way fall clear is a reset to 0.0 where
  the server stamps upstream's exact 1.0.
- McJtyLib's two-block UP/DOWN placement rule is out of scope (vanilla's look direction is used).

## Building and checking

Every command runs in this directory; `cargo horizon-mod` fetches the pinned SDK into
`.horizon/sdk/` (gitignored, never packed) on first use.

```sh
CARGO_INCREMENTAL=0 cargo test                              # the pure runtime, 24 tests
CARGO_INCREMENTAL=0 cargo clippy --all-targets -- -D warnings
cargo fmt --check                                           # not --all: .horizon/sdk is a path dep
rm -f Cargo.lock                                            # else the lock is packed and changes the sha256
CARGO_INCREMENTAL=0 cargo horizon-mod build                 # -> target/horizon-mod/restrictions.hmod
cp target/horizon-mod/restrictions.hmod ./restrictions.hmod
cargo horizon-mod check restrictions.hmod
cargo horizon-mod check restrictions.hmod --uses
cargo horizon-mod fits restrictions.hmod --build nightly
```

The in-game scenario is `tools/e2e.sh`; it needs a game built by the launcher with this mod
installed (`horizon-launcher native-build … --trust-native-code`), which this environment does
not have — see `notes.md`.

## Licence

MIT. The original copyright and permission notices travel inside the package (`LICENSE`,
`LICENSE-NOTICE.md`). Local-only until the maintainer approves publishing.
