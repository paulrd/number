# AGENTS.md — number (Tally)

Guidance for agents working in this repository. Read `README.md` and
`BACKLOG.md` first; `BACKLOG.md` is the durable handoff (current deployed state,
open items, "Rules that must not be broken", "Verify", "Handoff notes"). Read
the relevant `DESIGN-*.md` before changing behavior it specifies.

Legacy `.slim/deepwork/` files are old OMO-Slim state, not maintained. Do not
rely on them; record durable handoff facts in `BACKLOG.md` and update the
relevant design doc when behavior changes.

## Project in one paragraph

A Freenet dApp (UI display name **Tally**): one personal **zone** per owner with
8 child slots and a private address book; zones form a tree when parent and
child both sign the link. Payments route between zones through their least
common ancestor, including an endpoint as the LCA (implicit issue/burn). UI
shows only the owner's own zone. Values are i64 counts of hundredths. See
`README.md`, `DESIGN.md` (v4/v5), `DESIGN-payments-lca.md`, `DESIGN-v6.md`,
`DESIGN-network.md`, `DESIGN-regions-p1.md`, `DESIGN-rooms.md`,
`DESIGN-candidates.md`, `DESIGN-map.md`, `DESIGN-views.md`.

The repository, crate names, WASM filenames and `number.*` secret keys stay
`number` even though the display name is Tally, because renaming them changes
WASM bytes and re-keys every zone. User-facing copy says **zone**; code
identifiers, CSS ids/classes, signing domains and file names keep
`board`/`number`.

## Layout

- `contract/` — replicated zone contract (v6); canonical JSON, LWW on `seq`,
  tombstones, summary/delta sync, v4→v5→v6 migration.
- `delegate/` — holds owner seed, address book and background payment
  auto-advance; signs all records.
- `ui/` — TypeScript + Vite app, Vitest, Playwright offline e2e.
- `room/` — members-room contract (P3a). `candidate/` — candidates-room
  contract (P4a; separate WASM/tag `ZCR1`).
- `region/` — region blob/manifest contracts and `regions-tool`; `region/` is
  crates, `/regions/` is ignored generated data.
- `published/` — committed deployed artifacts and `manifest.json` (source of
  truth for current addresses).
- `scripts/` — reproducible build, artifact record/check, merge verify,
  Freenet upgrade scripts.
- `reports/` — upstream bug evidence and findings.
- `trie.db` — 13 GB local region source, gitignored, never commit.

## Prerequisites and build

Required: Rust per `rust-toolchain.toml` (includes `wasm32-unknown-unknown`),
`fdev`, `freenet`, Node.js 22.12+, `make`.

```bash
make build              # reproducible WASMs + UI bundle
make check              # fmt, clippy, tests: contract, delegate, room, candidate, regions, UI
make check-artifacts    # rebuild and byte-compare against published/
make verify-merge       # merge laws against the v6 corpus
make e2e-offline        # built UI + mock backend, includes axe
```

Focused targets: `make wasm`, `make contract`, `make delegate`, `make room`,
`make candidate`, `make ui`, `make room-check`, `make candidate-check`,
`make regions-check`, `make regions-wasm`, `make regions-tool`.

Local node and UI:

```bash
make node               # loopback node on :7510, data/logs under /tmp/opencode/number-node
make dev                # Vite on :8080, proxies /v1 to :7510
make node-isolated      # second node on :7511 (isolated dirs)
make node-network       # network mode, same dirs as make node
```

`make node` is local-only and cannot fetch peer contracts; cross-node tree or
payment tests need `make node-network` (and a network peer). Always pass
`--port` to `fdev` (it defaults to `7509`, which may be an SSH forward or live
node). The UI must be installed on the node for delegate auth; see `README.md`
("Frontend iteration"). Keep the dev server on loopback.

Browser smoke:

```bash
make e2e-offline
FREENET_BASE_URL=http://127.0.0.1:7510/v1/contract/web/<id>/ make e2e-gateway
```

Available skills: `dapp-builder` and `local-dev` cover Freenet dApp design and
local node interaction when loaded.

## Hard rules

### Artifacts and migrations (compiled bytes are the address)

- A contract id / delegate key is `BLAKE3(BLAKE3(wasm) || parameters)`.
  `published/` is the deployed address: never edit it by hand.
- Before changing contract WASM: append the outgoing contract code hash to
  `ui/src/migrations.ts` — `LEGACY_CONTRACT_CODE_HASHES` if the new contract
  accepts the old state, else `UNMIGRATABLE_CONTRACT_CODE_HASHES`.
- Before changing delegate WASM: append the outgoing key, code hash and webapp
  id to `LEGACY_DELEGATES` in `ui/src/migrations.ts`. Never remove registry
  entries.
- Record only with `make record-artifacts` (after the migration entry exists)
  and only when `make check-artifacts` passes. Room and candidate have separate
  registries (`make room-record`, `make candidate-record`).
- `scripts/build.sh` is the only supported WASM build: `--locked`, frozen path
  remap namespace, post-build path scan. Never change the remap roots
  (`/cargo`, `/rustup`, `/build`) or toolchain/lockfile casually — that re-keys
  everything.
- The code hash is BLAKE3 of the raw WASM, never the packaged container file.
- `cargo fmt` before recording (panic line numbers affect bytes).
- `region/tool` is built in release by `make regions-tool`; sign/publish/verify
  use that binary.

### Protocol invariants

- Frozen signing domains: `number:v2:slot`, `number:v2:contacts` (legacy only
  since v6), `number:v3:parent`, `number:v4:payments`,
  `number:v5:adjustments`, `number:v6:selfname`, `number:v6:childnames`.
  Never drop the room tags `ZMR1` (members) / `ZCR1` (candidate).
- `selfName` is dormant: v6 field and signing domain stay for compatibility,
  but the UI must not write, read or display it. `childNames` (signed by the
  parent) is the only live name record.
- Payment route table is implemented twice — `ui/src/payments.ts` and
  `delegate/src/advance.rs`. Any route change must land in both, driven by the
  same fixture-tree table.
- Candidate room is a separate WASM (`ZCR1`); never fold it into members room,
  reuse its code hash, or add open writes outside the candidate request queue.
- The owner public key is the stable anchor; the contract id moves with WASM.
- Delegate import is refused once a seed exists: anything that must survive
  import (counters, contacts) is written before the seed.
- State is strict (`deny_unknown_fields`); Delta/Summary are not. Keep signing
  bytes and wire formats stable unless intentionally migrating.
- Contract enforces signed parent and rejects self-parent; acyclicity and
  mutual agreement are UI/protocol concerns.
- Values are i64 counts of hundredths; UI uses BigInt/lossless-json.

### UI/behavior constraints

- The UI shows the owner's own zone only; no browsing other owners' zones.
- `childNames` is signed with the slot; renaming a contact does not re-sign old
  slots (documented limitation).
- Mutual links only: one-sided slots are pending/unconfirmed, never routed
  through; signed state is never auto-tombstoned.
- Map has no external requests/tiles; cells are never invented below the
  published dataset prefix (depth 7).

## Verification expectations

- Run `make check` and `make check-artifacts` for WASM/UI changes (both when
  artifacts changed); run focused crate/UI tests for smaller changes.
- Run `make verify-merge` for contract merge/delta/state changes.
- Run `make e2e-offline` for UI/browser flow or accessibility changes.
- Do not report completion with failing fmt/clippy/tests or a stale
  `make check-artifacts`.
- Expected suite sizes as of 2026-11 (see `BACKLOG.md` "Verify" for latest):
  contract ~123, delegate ~104, room ~21, candidate ~24, UI ~652, offline e2e
  ~41, merge 14 laws / 0 violations.

## Live deployment and test bed

Live state (contract/delegate/site ids, live zone) lives in `BACKLOG.md`
"Current state" — read it rather than trusting old notes. The test bed is VPS
`unstate.ca`, four `freenet network` services as user `paul`, APIs reached via
SSH-forwarded ports `7509` (D/root), `7511` (A), `7512` (B), `7513` (C).
Deployment is manual and operator-paced:

```bash
make build && make record-artifacts        # only when WASM changed
fdev --port 7509 publish --code delegate/build/freenet/number_delegate \
     --parameters delegate/webapp_contract_id.bin delegate
fdev --port 7509 website update --key number-local ui/dist
```

Do not publish, restart services, mutate live zones, or re-key delegates
without explicit user instruction. `fdev publish` alone does not arm wake-ups;
delegate re-key needs the app-origin install/unregister workaround described in
`BACKLOG.md`. The website key lives only on this machine at
`~/.config/freenet/website-keys/number-local.toml`.

Live checks (through SSH forwards):

```bash
node ui/e2e/readiness.mjs    # grants, addresses, scans, subscriptions
node ui/e2e/links.mjs        # parent tree + slot references, cycles
```

## Gotchas

- A delegate instance is pinned to one webapp origin. Two identities on two
  nodes need two webapp origins; smoke candidate sites need their own
  `WEBAPP_CONTRACT_ID=... make build` and must never be published to
  `number-local`; rebuild normally afterwards.
- Cross-node reads can be stale (GET serves local copy; update mesh relays only
  via connected co-hosts; anti-entropy is slow). P4f signed admission codes
  avoid owner→candidate reads; candidate→owner requests still use the room
  contract. See `reports/freenet-stale-contract-reads.md`.
- Room contracts silently skip invalid deltas: after any write, re-read and
  confirm the record/message is present before reporting success.
- A room message is signed by its author, not the room owner.
- A room is opened with `?room=<owner-id>`; join link uses `?root=`, a submitted
  request adds `?target=`. Do not reintroduce an automatic tree walk.
- The epoch secret is bound to the epoch it was sealed for; reseal at the seq
  you will sign, never store a blob sealed for a different epoch.
- `fdev` website updates can lag on the publishing node; verify per node.
- Region dataset is a prefix (max path len 7): cells below it are provisional
  and not canvas-selectable. Publisher seed is external to the repo.
- Makefile defaults `NODE_ROOT=/tmp/opencode/number-node` (historical path;
  override with `NODE_ROOT` if desired).
