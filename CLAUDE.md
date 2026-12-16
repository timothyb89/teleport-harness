# teleport-harness — architecture & contributor guide

Disposable, browsable dockerized Teleport clusters for end-to-end testing of any
teleport clone/branch, with feature/version-gated test plans (positive + negative)
that produce inspectable reports. Standalone repo, independent of the `~/projects/teleport-*`
clones — point it at any clone with `--repo`.

Grew out of a one-off kit in `teleport-b/genericoidc-test/docker/`. First real use: the
v18 `generic_oidc` backport.

## Environment (host)
- Docker via **lima** (`docker context` = `lima-docker`); the VM does linux/amd64 emulation.
  All images/binaries are **linux/amd64** (`platform: linux/amd64` everywhere).
- Host tools: `uv` (runs the `harness/` Python brain), `mkcert` (fallback TLS only), `jq`,
  `python3`, the messense glibc cross toolchain `x86_64-unknown-linux-gnu-gcc` (override via `HARNESS_CC`).
- Per-target secrets in gitignored `targets/<name>.env` (default `default`): `HARNESS_DOMAIN`,
  `DNS_PROVIDER=cloudflare`, `CF_DNS_API_TOKEN` (Zone:DNS:Edit), `ACME_EMAIL`, `INGRESS_PORT`.
- Requires a wildcard DNS record you control: `*.lab.<HARNESS_DOMAIN> A 127.0.0.1`.
- The Claude Code skill lives in-repo at `skills/` (version-controlled with the code) and installs
  as a personal skill via `bin/install-skills` (symlinks `skills/*` → `~/.claude/skills/`; backups
  go to `~/.claude/skill-backups/`, never inside the skills dir — anything there loads as a skill).

## Architecture
### Shared, long-lived infra (`ingress/`, one per host)
- `harness-ingress` (nginx `stream` + `ssl_preread`): L4 **SNI-passthrough** on host
  `:INGRESS_PORT` (default 8443). Per-cluster routes are files `ingress/dynamic/<id>.map`
  (`<fqdn> <container>:<port>;`); the harness writes them and runs `nginx -s reload`.
  Teleport still terminates its own TLS (keeps ALPN multiplexing).
- `harness-certs` (acme.sh): issues + renews ONE wildcard LE cert `*.lab.<domain>` via
  Cloudflare **DNS-01** into the shared `harness-certs` volume (issue-once, persisted →
  prod rate-limit safe). Every cluster proxy mounts it; browser/tsh trust it (public CA).
- Shared external docker network `teleport-harness` + volumes `harness-certs`/`harness-acme`.

### Per-cluster stack (`teleport-harness-<id>`, disposable)
Composed into `state/<id>/` by the brain from a **base scaffold + shared components +
one-or-more module fragments** (all jinja), then `docker compose up`. A single cluster can
run several modules (a plan) sharing one auth + shared components. The auth+proxy container
is `${id}-auth`, listens on `${PORT}`, mounts the wildcard cert, joins `teleport-harness`
with network alias `<id>.lab.<domain>` (east-west agents dial the FQDN so TLS matches; the
ingress reaches it by container name), `public_addr = <fqdn>:<port>`. Its bootstrap is
declarative + shared: the renderer collects every unit's roles/tokens into `$OUT/bootstrap`
+ a `bots.manifest`, and one shared `auth-entrypoint.sh` applies them (see Invariants).

### Build (`lib/build.sh`, content-keyed cache)
Teleport comes from ONE of three mutually-exclusive **sources**, resolved by `resolve_source`
and converging on the same two artifacts — `.cache/bin/<key>-<variant>/{teleport,tctl,tbot,tsh}`
and image `teleport-harness:<key>-<variant>`:
- `--repo <clone>` — cross-build (linux/amd64, glibc) from the clone's **currently checked-out**
  working tree, never switching branches, reusing its prebuilt webassets. Key = `git rev-parse HEAD`.
- `--package <tar.gz>` — a released `teleport-*-bin.tar.gz`: the four binaries (+ `fdpass-teleport`,
  which source builds don't produce) are unpacked by explicit member name, so the ~200 MB of
  examples/docs never hit disk. Key = the tarball's sha256. **No Go toolchain needed** (~15 s).
- `--binary <dir|teleport>` — prebuilt binaries already on disk; all four must sit in one
  directory (the harness drives tctl/tbot/tsh as much as teleport). Key = their combined sha256.

Everything downstream (render/compose/verify/report) sees only the image, so a package run is
identical to a source run **except that nothing can be BUILT from it** — see `requires_repo`.
Each source is verified linux/amd64 (ELF header) before the image build, so a darwin/arm64
binary fails with that sentence instead of a bare `exec format error` from docker. The source's
own version is discovered where it's free (a package's `VERSION` file, a binary probed with
`teleport version`) and recorded in `.cache/bin/<key>-<variant>/VERSION`, meta.env and the
report; `run-plan` uses it to default `--version` for gating (loudly logged) — a clone stays
explicit, since knowing its version would mean building it first.

### Python brain (`harness/`, run via `uv`)
The data + decision layer — YAML parsing, feature/version gating, `checks:` validation,
the verifier, AND compose rendering — lives in the typed `harness/` Python package (pydantic
models, real YAML parser, jinja2, a docker `Cluster` seam), NOT in grep/sed/awk/heredocs. The
shell shells out via the `pybrain` helper (`lib/common.sh` → `uv run --project $HARNESS_ROOT harness …`).
Subcommands: `validate [module]` (schema + verb/arity check — used by `doctor`),
`gate <module> [--features] [--version]` (exit 3 == skip), `meta <module> <field>`,
`checks <module>` (validated `verb args` lines), `verify <module> --cluster-id <id>` (run checks,
structured JSON w/ a proof registry), `render --modules a,b,c --out <dir> …` (compose N modules +
components; also emits `setup.json` — a provenance manifest of the roles/tokens/bots/services it
created, each with a source link, that the report renders directly),
`plan-resolve <plan> [--features] [--version]` (gate each module → run/skip JSON),
`agent-run <module> --cluster-id <id>` (host step for agent-driven modules: drive the workbench
with a locked-down `claude -p`; no-op if the module has no `agent:` block — see `harness/agent.py`),
`report-md --state-dir <dir>` (rich markdown report). All unit-tested
(`tests/`, `uv run --extra dev pytest`) — the harness's correctness bar. A bad `module.yaml`
(typo'd verb, wrong arity, unknown key, bad version) fails fast with a clear message instead of
deep in the verify retry loop. Docker/nginx/cert/build **plumbing stays in `lib/*.sh`** — the
brain owns decisions + rendering, the shell owns orchestration.

### Module contract (`modules/<name>/`)
- `module.yaml` — gating (`provides_feature`, `requires_features`, `min_version`)
  **plus** the verification spec. `#` comment lines allowed. Parsed + validated by the Python
  brain (`harness/models.py`); run `cluster validate <name>` to check it. Two shapes:
  - **`claims:` + `preconditions:` (preferred for new modules)** — say WHAT the module proves
    and WHY the evidence establishes it. Each claim is `{id, statement, why, checks: |}` with
    its checks NESTED inside it (not cross-referenced by id, so a claim can't reference a
    missing check and a check can't be orphaned). `preconditions:` is scaffolding — the
    checks that prove the scenario was set up (a bot really joined, an identity was really
    written). Rationale: a check rarely means anything alone. `resource_field_not
    …bound_bot_instance_id 000…` is only meaningful beside "a real bot bound a key first" and
    "an apply carrying that nil UUID was accepted" — the argument is a property of the GROUP,
    so the group is what gets a name, a statement and a rationale. Without this the report is
    evidence with no argument, and a reviewer has to reverse-engineer which verdicts add up
    to what. A failing PRECONDITION marks its claims **UNTESTED**, not DISPROVEN — the run
    never exercised them, and asserting a disproof it can't support is worse than saying so.
    A claim also takes `artifacts:` — module-relative paths (`scripts/mutate.sh`,
    `config/x.yaml.j2`, `bootstrap/y.yaml.j2`) mapped to their bundle locations and rendered
    as links, validated to exist so a typo can't become a dead link in a shared gist. Write
    `why` as short markdown (bold leads + bullets), not a paragraph.
  - **per-check `# note`** — a trailing ` # ...` on any check line replaces the verb's message
    in the report's detail column. For verbs that can only restate themselves there
    (`log_count …RESULT foo: PASS` → "1 match(es) for /RESULT foo: PASS/") this is where the
    author says what the match MEANS. The verb's message still appears under the proof, so
    nothing is shown twice. Split is on `" # "`, so `#` inside a regex is untouched.
  - **flat `checks: |`** — the original shape, still fully supported (most modules use it).
    A module may use both; flat checks render under "Other checks".
  - **`exclusive: true`** — this module DISRUPTS the shared cluster (today: restarts auth to
    exercise a startup-only path) and cannot share one. `plan-resolve` refuses to compose it
    with siblings. Not a style rule: composing `bound_keypair_apply_on_startup` (auth restart
    every ~30s) with `bound_keypair_status` made the latter's `tctl create` calls fail against
    an unavailable auth, and the plan reported a status-preservation defect in NEITHER module.
- `services.yml.j2` — a jinja **fragment** (a partial compose: `services:` + optional `volumes:`)
  with just this module's bots/agents. The renderer (`harness/render.py`) deep-merges it onto the
  base auth scaffold + any shared components. Context = cluster vars (`cluster_id`/`fqdn`/`port`/
  `image`/`out`/`module_dir`/`scripts`) merged with the module's `render.yaml`.
  **Mount scripts from `{{ scripts }}`, never `{{ module_dir }}/scripts`.** The renderer copies
  a unit's `scripts/` into `$OUT/scripts/<unit>/` and points `{{ scripts }}` there, so the
  script ships inside the run bundle (`rendered/scripts/…`) and therefore in a `share` gist —
  `harness share` walks `rendered/` recursively. A script-backed check is otherwise
  unreviewable: it cites a log line whose meaning lives in a file that was never published.
- `render.yaml` *(optional)* — render context: `components: [oidc-server]` (shared deps to pull in),
  `auth_env: {…}` (unioned onto the auth service), `bots: [{name,roles,token}]` (bootstrapped bots),
  and any template vars. `config/*.j2` — teleport/tbot configs. `bootstrap/*.yaml[.j2]` — roles +
  provision-token resources applied at bootstrap (rendered if `.j2`). `prebuild.sh` *(optional)* —
  imperative pre-step (build a side image), run with the context as `UPPER_CASE` env (incl.
  `$REPO`, the clone path — how `terraform-runner` builds the provider, and `$OUT`, the state dir).
  **`requires_backend: docker`** — this unit only runs on the docker backend (`tpm`: its
  client is a lima VM on the docker host; `k8s-runner`: k3s in a privileged container with
  its own cgroup namespace). Inherited from components like `requires_repo`;
  `gate`/`plan-resolve --backend k8s` SKIP such a module with the unit's name, and
  `kube-render` refuses it. Everything else must TRANSLATE: `harness/kube.py` turns the
  rendered compose into k8s objects and rejects any compose key, mount form or network
  shape it has no rule for — adding one to a fragment means adding a rule there too
  (`tests/test_kube.py` snapshots every module, so the diff is reviewable).
  **`requires_repo: true`** — this unit BUILDS from the clone (a `prebuild.sh` `go build`, a
  `{{ repo }}/docs` mount), so it cannot run against a `--package`/`--binary` source. A module
  inherits it from its components (`terraform-runner`, `k8s-runner`), so `terraform_bot` and
  `operator_generic_oidc` need no annotation of their own. `plan-resolve`/`gate` (given
  `--no-repo`) SKIP such a module with the unit's name as the reason, and `render.py` refuses
  outright if one reaches it anyway — better than mounting an empty `/docs` or building nothing.
- `checks.py` *(optional)* — Python. Preferred form is an ACTOR: `def act(cluster, nodes) ->
  list[dict]` returns observation records and runs BEFORE the declarative checks, so
  `observation_*` verbs (addressing it as the actor `host`) do the judging — needed when the
  action can only run host-side, e.g. restarting auth (`bound_keypair_apply_on_startup`). The
  harness persists what it returns to the state dir, and copies checks.py into the bundle so
  a proof can link to it. The older escape hatch `def checks(cluster, nodes) ->
  list[CheckResult]` both acts and judges, runs after, and is for checks not expressible as a
  declarative verb. Gets the same
  `Cluster` seam (`cluster.exec_rc/logs/file_nonempty/get_nodes`) the built-in asserts use,
  so it's consistent + testable. (The old bash `checks.sh` is gone — all three modules are
  now fully declarative; add a verb to `harness/verify.py` + `harness/checks.py` before
  reaching for the escape hatch.)
- Plus whatever the module needs (config templates, scripts, extra service images, resource generators).

### Components (`components/<name>/`)
A **shared service dependency** (not a test unit — no `checks:`) that multiple modules can pull
in via `components: [<name>]` in their `render.yaml`. Same fragment shape as a module
(`services.yml.j2` + optional `render.yaml`/`prebuild.sh`/`config/*.j2`/`bootstrap/`). The
renderer includes each referenced component once (deduped) and merges its services/volumes. Today:
`components/oidc-server/` — the trivial in-cluster IdP (OIDC discovery + JWKS + `/token` +
`/k8s/token` for k8s SA JWTs), reused by `generic_oidc` (and, once built, `kubernetes`).

### Plans (`plans/<name>.yaml`)
A **multi-module plan**: `name`, `description`, `modules: [a, b]`. `run-plan <name>` composes all
listed modules (+ their transitive components) into ONE cluster, gates each independently (gated-out
modules are SKIPped and left out of the compose), verifies each, and writes one report with per-module
`results-<module>.json`. `run-plan <name>` resolves `<name>` to a plan file or, failing that, a single
module (back-compat). Today: `plans/bots.yaml` (tbot + bound_keypair — composition smoke test).

### Verification (`harness/verify.py`, `harness/cluster.py`; `lib/verify.sh` is a 6-line shim)
`run-plan` calls `harness verify <module> --cluster-id <id>`: the brain parses + verb/arity-
validates the module (invalid → immediate FAIL), then runs each check against the live cluster
and prints `  PASS|FAIL|SKIP <msg>` lines + one `RESULT: PASS|FAIL` (only FAIL fails the run;
SKIP is a neutral not-yet-satisfied soft check), exiting non-zero on FAIL. Evidence is a
first-class **`ProofItem`** (Foundation A): a check no longer welds its proof inline — it
references one or more shared, run-level proof items by id, so several checks can cite ONE proof
and the FULL (untruncated) content is preserved for review. A ProofItem is
`{id (content-hash), kind (log-excerpt|audit-event|node-record|command|file|text), title,
content, lang, source}`, where `source` is a bundle-relative link to the artifact (a per-service
`logs/<svc>.log`, a rendered resource). `collect_proofs` hoists+dedups them. Shown indented
(`↳ <title>` + content) in the console, in `state/<id>/results-<module>.json`
(`{status,verb,args,msg,proof_refs,assertions}` per check — `assertions` are the individual
conditions the verb published, e.g. audit-event `field = value` pairs, rendered as a "Checks
against this proof" list under each proof — + a top-level `proofs` registry + a captured node
inventory), and in the markdown report as a check TABLE linking to per-proof anchored sections
(untruncated, fenced). The report reader falls back to the legacy inline evidence/excerpt shape
for older bundles.
All docker interaction goes through the `Cluster` seam (`harness/cluster.py`) so asserts are
unit-testable with a `FakeCluster` (they never were in bash). Adding a verb = an impl in
`harness/verify.py` `IMPLS` + a `VerbSpec` in `harness/checks.py` (a test enforces they match).
Current verbs: `node_present`/`node_absent`/`node_scope`/`node_count`/`scoped_node_count`,
`log_contains <suffix> <regex…>` (case-insensitive; SKIP on no match),
`log_must_contain <suffix> <regex…>` (the same match with FAIL on no match, and the log
TAIL as the failure proof so a miss is diagnosable from the report alone. `log_contains`
is deliberately soft — right for a diagnostic that should go neutral once a bug is fixed,
wrong for a line the module ASSERTS, where a miss reads as a neutral skip and the run
stays green. Both the `--globoff` and scoped-SQN traps below are that mistake.
`log_count … ge 1 <re>` says the same thing; this exists so the common case reads as what
it means instead of as a tally),
`log_count <suffix> <eq|ne|lt|le|gt|ge> <n> <regex…>` (assert the COUNT of matching log
lines against a threshold — proves e.g. "≥3 joins drove traffic yet discovery was fetched
≤1×"; proof lists the matched, line-numbered lines),
`audit_event <event-type> [field=value…]` (inspect a STRUCTURED audit event from the JSON file
backend — matches one event of that type where every `field=value` holds, value-compare
case-insensitive; renders the FULL event as pretty-JSON proof. Two lines selecting the same event
dedup to one proof both checks cite. FAIL if none matches), `bot_joined <name>
[method]` (prefers the structured `bot.join` audit event → JSON proof; falls back to scraping the
text log), `output_file`/`no_output_file <suffix> <path>`, `identity_authorized <suffix>
<identity-path> [auth-server]` (runs `tctl --identity … tokens ls`), `identity_scope <suffix>
<identity-path> <scope>` (asserts `tsh status --identity` shows the scope — scope-pin proof),
`tsh_ssh <suffix> [login]` (admin identity), `tsh_ssh_as <suffix> <identity-path> <node-suffix>
[login]` (tsh ssh from a container using ITS OWN identity → `echo harness-ok`; a bot's practical
end-to-end access test),
`resource_present <kind/name>` (a live resource exists — `tctl get <kind>/<name> --format json`
returns it; FULL JSON proof; e.g. asserting what a terraform apply created),
`resource_field <kind/name> <dotted.path> [expected]` (a field on a live resource is present,
and — with `expected` — equals it by case-insensitive substring; missing resource OR path FAILs —
how `terraform_generic_oidc` surfaces the must_match_fields bug),
`observation_unchanged <suffix> <case> <field…>` / `observation_equals <suffix> <case> <field>
<expected>` (assert over what an in-cluster ACTOR RECORDED, read from `/out/observations.json`:
one `{case, at, token, applied, before{}, after{}}` record per case. The act-and-record split —
a script that mutates state is often the only thing that can see a before/after across its own
mutation, but if it also JUDGES, the module can only grep its log for `RESULT foo: PASS` and the
report cites a magic string whose meaning lives in the script. Recording instead makes the proof
the observed VALUES, the detail generated from them rather than author-asserted prose that goes
stale, and `at` gives per-case timing for free. `observation_equals` proves a write LANDED, so
"unchanged" is distinguishable from "the mutation never happened". Unrecorded field or missing
case = FAIL, listing what WAS recorded. `bound_keypair_status` is the worked example),
`resource_field_not <kind/name> <dotted.path> <rejected>` (a field is present AND does not
match `rejected` — the discriminating counterpart to `resource_field`, for when the failure
mode SUPPLIES a value rather than leaving a hole. `bound_keypair_status` re-applies a token
carrying a forged `bound_public_key`, and a bare `resource_field …bound_public_key` PASSES on
that worst outcome because the forgery is still a value; naming the rejected sentinel is what
makes it fail. Absent/missing FAILs too — "absent" is not "not the bad value"),
`k8s_resource_present <kind/name>`/`k8s_resource_field <kind/name> <dotted.path> [expected]`/
`k8s_condition <kind/name> <condition-type> [expected-status]` (the KUBERNETES side of an
operator test, via `kubectl get -o json` inside the k8s-runner component's k3s — `<kind/name>`
resolves in the fixed `teleport` namespace, `cluster.KUBE_NAMESPACE`. Pair them with the
Teleport-side `resource_*` verbs: together they localise a failure to "the CRD schema rejected
it" vs "the operator never reconciled it" vs "it never reached Teleport". `k8s_condition`
defaults to expecting status `True` and surfaces the condition's message on failure),
`agent_result [expected-status]` (surface an AI agent's findings from `agent-result.json` — the
agent's self-verdict + every snag it reported become proof + assertions; ADVISORY: FAILs only if
no valid result was produced, or, with `expected-status`, if the agent's self-status differs. The
run is gated by the OBJECTIVE verbs beside it, not the agent's opinion — see `docs_bound_keypair`).
Node/container args reference the nodename suffix after `<id>-`.

Modules today: `generic_oidc` (agents AND bots join via OIDC JWTs — discovery over a
custom CA via a self-signed `oidc-ca` server + static_jwks, unscoped + scoped), `tbot` (Machine ID bot joins +
identity output, token method), `bound_keypair` (bot joins via bound_keypair with a preset
registration secret), `kubernetes` (bots join via k8s SA JWTs — both `oidc` and `static_jwks`
types — minted by the shared `oidc-server` component), `oidc_caching` (a repeated-join probe
proves the auth server's shared `oidc.CachingTokenValidator` actually caches — N fresh kube
`oidc` joins against a DEDICATED in-cluster IdP, whose isolated request log shows discovery +
JWKS fetched only once across all joins via `log_count`), `oidc_response_limit` (proves the
shared `lib/oidc.OIDCRoundTripper` response-size cap, ~1 MiB, is enforced end-to-end AND fails
fast: three kube-`oidc` bots validate through the caching validator — one joins a well-behaved
IdP (succeeds), two join dedicated hostile IdPs that oversize the discovery doc (which then
HANGS the connection open) or the JWKS, and are denied with the size error at the right fetch
step, producing no identity; the hang case proves the fetch aborts instead of draining an
over-limit body — the behavior removed in the teleport.e→OSS move of this round tripper),
`terraform_bot` (drives a DEV build of the Teleport **Terraform provider** against the cluster:
`terraform apply` creates a `teleport_bot` + `teleport_provision_token`, then `resource_present`
asserts both exist — proves the whole build→identity→apply→state pipeline; OSS, no gate),
`terraform_generic_oidc` (terraform sets `must_match_fields` on a generic_oidc join token, then
proves it's ENFORCED at join — a KNOWN-FAILING probe with a subtle root cause: the field is
excluded from the generated provider schema, so the provider SILENTLY DROPS it (apply SUCCEEDS,
token created WITHOUT the field — not a loud error). The behavioral tell: it pulls in the
oidc-server component and a negative join test — two agents present a JWT that satisfies allow_any
(sub) but differ in the `org` claim; the wrong-`org` agent WRONGLY joins today (dropped field =
no matcher) and must be denied once the field round-trips. `resource_field` + `node_absent` FAIL
today and flip to PASS with no edits once the provider bug is fixed. Gated on generic_oidc),
`docs_bound_keypair` (a NEW *kind* of module — **agent-driven**: a locked-down AI agent follows
the real Bound Keypair getting-started guide to onboard a bot `docbot`, reporting every doc snag.
The agent's `run()` tool execs ONLY inside a disposable `workbench` container [see the agent-runner
component]; its findings are ADVISORY (`agent_result`) while OBJECTIVE checks gate: `bot_joined
docbot bound_keypair` + `resource_present bot/docbot`/`token/docbot-token`. The host-side agent is
`claude -p` on the user's subscription — no API key. The WHOLE `{{ repo }}/docs` tree is mounted
`:ro` so the guide's `(!docs/pages/includes/…!)` directives resolve to real files (the prompt tells
the agent to follow them); gated on bound_keypair, min v18),
`operator_generic_oidc` (a NEW *kind* of module — **in-Kubernetes**: the Teleport OPERATOR,
built from the clone and running in a disposable in-cluster k3s [the k8s-runner component],
creates resources carrying a `google.protobuf.Struct` field from CRs. FOUND A REAL BUG and is
now the REGRESSION GUARD for its fix: crdgen emitted `additionalProperties: true` for Struct
[`crdgen/schemagen.go`, the `.google.protobuf.Struct` case], which gives the map's values NO
schema — so the API server pruned everything one level down. Strict clients saw `unknown field
"…must_match_fields.nested.deep"`; non-strict ones silently stored `nested: {}`, degrading a
security matcher to an existence check. Fix is one line —
`x-kubernetes-preserve-unknown-fields`, as `Labels` ~80 lines above already used. The two
CANNOT coexist: preserve-unknown-fields only stops keys with no schema being DELETED, while a
non-nil additionalProperties gives every key a route into a nil schema, so pruning still
descends. Covers ALL THREE Struct sites, because ONE crdgen path generates them and they live
in SEPARATE generated CRDs: classic provision token [flat + nested `must_match_fields`], the
scoped-token CRD [same field, different proto + different CRD file], and WorkloadIdentity's
`spec.spiffe.jwt.extra_claims` [the only one outside generic_oidc — catches a fix narrowed to
join tokens]. Each `must_match_fields` shape has an ok/bad agent PAIR differing in exactly ONE
claim, so ENFORCEMENT is proven and not merely storage — the `nested: {}` failure mode leaves a
token that exists, reconciles, and still admits the wrong agent. Nested claims are minted via
the oidc-server's `?json=` param [`?claim=` can only produce strings]. WorkloadIdentity is a
storage round-trip, not a join test. Needs `TELEPORT_UNSTABLE_SCOPES=yes` on auth [auth_env].
The SCOPED case stops one step short of a round trip, and that is now asserted rather than
worked around: since RFD 328 [#69074, in master and v18 alike] an operator with no `-scope`
flag decodes a scoped CR and then REFUSES to reconcile it [`reconcilers/generic.go`
checkScope], so the module asserts `ValidStructure=True` + `ValidScope=False` — the decode is
what exercises crdgen; only the write is gated. Making the write observable needs a SECOND,
scoped operator [a scoped one refuses every UNSCOPED CR here] joined with a SCOPED token
[tbot rejects an unscoped identity in scoped mode] plus KUBE_NAMESPACE/RELEASE_NAME —
written up atop `config/op-cr-scoped.yaml.j2`. Structured as `preconditions:` + four
`claims:`. VERIFIED live: 28/28 on `~/projects/teleport` v19 master pre-RFD-328, and 27/27 on
the v18 backport `83616d67b317` after the restructure; auth's own denial reads `nested.deep
must be "harness-nested" but got wrong-nested-value`. Write-up:
`~/projects/teleport/operator-crdgen-struct-bug.md`; gated on generic_oidc, min v18),
`bound_keypair_status` (the bound_keypair token `.status` rule on the **UpsertToken RPC** path —
what `tctl create -f`, the Terraform provider and the operator all reach; complements
`bound_keypair_apply_on_startup`, which covers the restart path. A real tbot binds a keypair,
then a `bkstatus` mutator re-applies the token over a bot identity and proves that for an
EXISTING token `.status` is preserved and an incoming `.status` is discarded, while spec edits
still land; a spare token proves create-accepts / upsert-discards / delete+recreate-sets by
applying ONE file twice with opposite expected outcomes. Two lessons are baked in. (1) `tctl
get` reads through the auth CACHE, so a read straight after an apply can return the PRE-write
token — "status preserved" and "stale read" are indistinguishable, and a pre-fix run passed a
case for exactly that reason. Every apply therefore carries a DISTINCT `recovery.limit`
sentinel and the mutator blocks until it is visible before asserting; the barrier doubles as
the spec-edit assertion. (2) Presence-only checks are unsound when the failure mode SUPPLIES a
value — hence `resource_field_not`. NEGATIVE-CONTROLLED: 6 FAIL / 10 PASS at the pre-fix commit
`e98f39c334e` (twice, identical) and 16/16 with the fix; gated on bound_keypair, min v17).
`tpm` (a NEW *kind* of module — **host-side VM**: its joining client is a lima VM with an
emulated TPM, not a container, because a TPM is handed to a guest kernel by the hypervisor
and cannot be given to a container here. `prebuild.sh` mints two CAs, manufactures TPM state
whose EKCert is signed by one of them, creates the VM, pre-seeds that state, boots it, stages
a guest-arch tbot and asks `tbot tpm identify` what the device looks like; `checks.py`'s
`act()` then drives 18 cases. The design choice that makes it cheap: every case varies the
TOKEN, never the device, so ONE VM boot covers the whole matrix — 12s for 18 cases, and a
re-run against a live cluster with `TPM_FORCE=1` is ~14s. Covers, unscoped AND scoped: EKCert
CA verification (right CA joins / unrelated CA denied), the root-not-issuer trap, allow-rule
matching on `ek_public_hash` and `ek_certificate_serial` (correct CA in all four, so only the
matcher can explain a denial), and admission-time validation of a serial pinned with no
`ekcert_allowed_cas`, where the two token kinds DELIBERATELY DIVERGE and the module asserts
both sides: a SCOPED token always requires CAs alongside a serial
[`lib/scopes/joining/token.go` validateTPM], while CLASSIC ProvisionTokenV2 keeps its older
hash-OR-CAs rule [`lib/services/local/provisioning.go` validateTPMToken] because tightening
it would reject tokens already in the field. `serial-hash-no-cas` is the ONLY config the two
rules disagree about, so it is the one case whose verdict differs by kind (rejected scoped,
accepted classic) — one claim pins each side, and if they ever AGREE on it one side of the
split has been lost. Requires `--ent` [tpmjoin.CheckTPMRequest refuses OSS outright] +
lima/qemu/swtpm/gnutls; `cluster teardown` deletes the VM. VERIFIED live: 20/20 on
`~/projects/core` @ eb4ab6f769a7, when the strict rule still applied to BOTH kinds — the
classic half was re-pointed at the reverted behavior and has NOT been re-run live since),
`scoped_app_access` (tbot's `application` output + `application-tunnel` in SCOPED mode, end to
end against a real httpbin — the first module to exercise an app, and the first to test a tbot
SERVICE rather than a join method. The change under test lets both services take a
scope-qualified `app_name` [`<scope>::<app>`], select the app with a `resource.scope`
predicate, and issue through `GenerateScoped`+`identity.UsageApp`; lib/tbot's unit tests assert
the CERTIFICATE against a stub app and stop there. The discriminating design: the app `httpbin`
is registered TWICE — scoped by a scope-pinned App agent, unscoped by another — at DIFFERENT
go-httpbin backends run with `-use-real-hostname`, so `/hostname` names which app answered and
a scope-blind lookup is caught reaching the wrong one instead of passing on a bare 200. A
credential-free `probe` container is the client: it curls both tunnels, reads the route-to-app
out of the written cert's SUBJECT and re-uses that cert against the proxy at the app's derived
address, RECORDING each case as observations. Also covers the out-of-scope-app denial and all
three configs the change rejects. NEGATIVE-CONTROLLED: 24/24 on the branch, 18 FAIL / 6 PASS on
a clone with every other scoped-app piece but not the tbot side).
`terraform_native_join_lb` (a NEW *kind* of environment — an **L7 load balancer in the path**:
nginx terminates TLS in front of the proxy with `http2` OFF, so its ALPN advertisement is
`http/1.1` alone and gRPC's `h2` gets a fatal `no_application_protocol`. Written to localise a
customer report against the Terraform provider's NATIVE MachineID joining, and the localisation
is the finding: an ALPN-stripping LB ALONE does not break the provider. Four runners differ in
ONE value each — via the LB / via the LB with an unreachable advertised tunnel address / via the
LB with a tbot identity file / straight at the proxy — so each verdict brackets one variable.
The bot's JOIN succeeds in every case (`bot_joined` on the FAILING runner's own bot, plus
`log_count … eq 0 joining with token`), which is what rules the join method out and makes the
customer's env0 irrelevant: `integrations/lib/embeddedtbot` hardcodes AddressKind=auth +
AllowProxyAsAuthServer, and its `dialDirectly` never sets `ALPNConnUpgradeRequired`, so only the
DIRECT half of `lib/tbot/client.New`'s dial pair cannot survive the LB — the reverse-tunnel half
detects and performs the connection upgrade and rescues it. Reproducing the report therefore
needs a SECOND fault, and the module injects it per-CONTAINER with `TELEPORT_TUNNEL_PUBLIC_ADDR`
(the supported override of exactly the value the resolver reads) pointed at a **tarpit** that
accepts TCP and never answers. That precision is load-bearing: gRPC only says `while waiting for
connections to become ready` when it recorded NO connection error, so the reported error proves
the fallback STALLED rather than failed — a refusal would read `latest balancer error: …`. The
stall is unbounded because the tunnel dial's 30s timeout exceeds the provider's hardcoded 20s
preflight budget (`integrations/terraform/provider/credentials.go`). Nothing here mutates the
cluster — the proxy keeps its own `public_addr` and auth keeps its FQDN alias — so it needs no
`exclusive: true` and composes freely. Pulls in terraform-runner + oidc-server; the join method
is `kubernetes` purely because it needs no cloud),
`workload_identity_slow_start` (a NEW *kind* of environment — a **DEGRADED LINK**: `tc netem`
inside the container's own netns, which works under lima's rootless docker with `cap_add:
[NET_ADMIN]` — see the netem invariant below. Written for the removal of a hardcoded
`time.After(10 * time.Second)` from `lib/tbot/services/workloadidentity/workload_api.go`
setup(), which made tbot's workload-identity-api give up on a constrained uplink where the
initial impersonated identity took longer than that to issue. Two profiles differing in ONE
value — the qdisc — run the same tbot config: `fast` (unshaped control) and `slow` (`delay
900ms rate 64kbit limit 40`). The shaper OWNS the namespace and tbot joins it via
`network_mode: service:`, so `service_healthy` on "qdisc installed" makes the shaping provably
precede tbot's first packet; the obvious inverse (sidecar joins tbot's netns) RACES, because
an unshaped join finishes in under a second. The measurement is the wait itself, read
host-side by `checks.py`'s `act()` from the two DEBUG lines the fix added around it. EGRESS
ONLY, which is both a constraint and the point: it is what the customer had (a deep outgoing
queue), and ingress shaping would need an `ifb` module a rootless container cannot load.
NEGATIVE-CONTROLLED against a pre-fix `tbot` cross-built into a `--binary` dir (a `--repo`
rebuild would NOT do — `SOURCE_KEY` is `rev-parse HEAD`, so an uncommitted revert collides in
the build cache): 13/13 with the fix (`fast` waits 0.14s, `slow` waits 21.54s and still serves
an SVID) and 9 PASS / 4 FAIL without it, where ONLY the shaped profile flips — `slow` logs
`timeout waiting for identity to be ready` and never serves, while every `fast` check still
passes. OSS: plain WorkloadIdentity issuance has no entitlement gate; the enterprise piece is
the X509 issuer OVERRIDE, which is `workload_identity_sds_override`'s business, not this
module's),
`scoped_usage_mode` (scoped token `usage_mode: single_use` across EVERY join method — written
for core `128a190f596`, which made `validateUsageMode` [lib/scopes/joining/token.go, called from
StrongValidateToken only] an allowlist and moved `UseScopedToken` into `makeHostResult` so every
scoped HOST join consumes the token, where before only `token` did and most methods silently
treated single_use as unlimited. Two halves. ADMISSION: an actor creates each of the 18 methods'
scoped Node tokens as `single_use` AND as an `unlimited` twin with a byte-identical method spec
— the twin is what proves the spec valid, so a rejection is attributable to the usage mode — and
records accepted/rejected-for-usage-mode per case; the allowed/denied expectation per method
lives in module.yaml, one check each. JOINS, for the three methods the harness can mock
(`token`, `generic_oidc` + `kubernetes` via static_jwks from the oidc-server): a single_use
token gets an ORDERED agent pair — the second waits on the first's diag `/readyz` in its
entrypoint, deliberately not `depends_on: service_healthy` (a first agent that never joined would
fail compose `up` instead of the checks) — and must admit exactly one, proven by `node_absent`
+ the `instance.join` limit code `TJ002L` (emitted only for ErrTokenExhausted) + the token's
recorded `status.usage.single_use.used_by_fingerprint`; an otherwise identical unlimited token's
pair both join. A Node agent redeems its token ONCE (the Instance join; role certs come from
that identity, lib/service/connect.go), so single_use cannot lock out the first agent. Agent
pairs share one config: nodename defaults to the OS hostname, set via compose `hostname:`.
NEGATIVE-CONTROLLED: 70/70 on the fix; on its parent exactly the predicted 22 FAIL — 7 CI/TF/
bound_keypair methods accept single_use (github/gitlab already rejected it) and the oidc/kube
second agents join — while `token` stays PROVEN. Admission-only for ec2/iam/gcp/azure/oracle/tpm),
`legacy_bot_join` (the LEGACY join service after core `d6fad5b83cb` removed the trusted
`BotInstanceID`/`BotGeneration`/`PreviousBotInstanceID` fields from `RegisterUsingTokenRequest`.
There is no runtime switch to force legacy joining, so `prepare-test-build.py` wires Auth's
existing `DisableJoinV1` test option to `HARNESS_TEST_DISABLE_JOIN_V1` in a SCRATCH source
tree, and the module runs against that `--binary` build (built on buildbox), with an old tbot
staged via `HARNESS_LEGACY_BOT_JOIN_OLD_TBOT`. Compatibility: current + pre-fix tbot onboard
and renew via legacy bound_keypair (pre-fix then upgraded in place, same instance per the
audit log), and pre-fix tbot joins via `token` over the Proxy HTTP endpoint. Security: a
`legacy-forge` actor POSTs a valid `token` join for bot A to `/webapi/host/credentials`
naming bot B's instance with generation 99. Pre-fix, Auth trusts the fields, refuses the join
as a generation mismatch, and LOCKS B's instance — a cross-bot DoS from an unauthenticated
endpoint. Two timing traps are handled in the script: a renewal right after onboarding reads
the token through Auth's CACHE and sees no bound key, so it waits for the binding; and the
Proxy's join forwarder can surface Auth's Unimplemented as `code = Unknown desc = EOF`.
NEGATIVE-CONTROLLED: 21/21 on the fix, 16 PASS / 5 FAIL on a `d9c221f4b87` server where only
the forge claim flips),
`tbot`/`bound_keypair` differ only in join method + bootstrap + config; a new join-method module
is a ~25-line `services.yml.j2` fragment + `bootstrap/` + `checks:`.
Components today: `oidc-server` (shared IdP; serves the wildcard LE cert so the kube `oidc`
type — system-trusted, no custom-CA — validates it; opt-in HOSTILE flags
`-oversize-endpoints=discovery,jwks` / `-oversize-bytes` / `-hang-after-oversize` make a
dedicated instance bloat + optionally never-close a response, to test a client's size cap),
`terraform-runner` (shared plumbing for the terraform_* modules: a `prebuild.sh` cross-builds
`terraform-provider-teleport` from the clone's working tree — `make build OS=linux ARCH=amd64`,
CGO-off, into `$OUT/tf-plugins`, NOT SHA-cached so an uncommitted provider fix always rebuilds —
plus a privileged `tf-admin` bot + tbot writing an identity to the `tf-identity` volume. Modules
add their own runner container that mounts these + `{{ shared_scripts }}/tf-entrypoint.sh`, which
uses a `dev_overrides` `.terraformrc` to run `apply` with NO init/lockfiles. Auth is
`identity_file_path` because the provider REJECTS the token join method. Engine is HashiCorp
Terraform (`tf_image`/`tf_bin` in each module's render.yaml; OpenTofu is a two-var swap)),
`agent-runner` (shared plumbing for **agent-driven** modules: a privileged pre-seeded `agent-admin`
bot + tbot writing an identity to the `agent-identity` volume, so an AI agent runs `tctl` with no
login/MFA [the lib/admin.sh trick]; a `prebuild.sh` mkdirs the `$OUT/agent/out` bind. Each agent
module adds its own `workbench` runner container [mounts the identity `:ro` + docs `:ro` + `/out`]
that the host-side agent drives via `docker exec`. Containment: the agent's ONLY tool is a single
MCP `run(cmd)` [`harness/agent_mcp.py`] that execs inside that one named container — never the
host; `harness/agent.py` assembles the locked-down `claude -p` [`--allowed-tools`
mcp__workbench__run, all host built-ins `--disallowed-tools`, `--permission-mode dontAsk`,
`--strict-mcp-config`, a PreToolUse hook, scratch cwd] and reads the agent's `agent-result.json`
back)),
`k8s-runner` (shared plumbing for **in-Kubernetes** modules — FULL DESIGN + host requirements +
troubleshooting: **`docs/kubernetes.md`**. A disposable k8s node runs as an ORDINARY compose
service [`rancher/k3s`, container `<id>-k3s`], NOT kind/k3d/minikube — so `teardown` is already
correct [`compose down -v`] and nothing is registered on the host to leak; concurrent clusters
coexist [everything namespaced by cluster id; verified with 2 simultaneous runs]. A `prebuild.sh`
cross-builds the operator CGO-FREE for the docker daemon's NATIVE arch [the k8s side is
deliberately NOT amd64 — emulating a control plane is slow and a cross-arch image won't resolve
on the node; the operator only speaks gRPC], packages it, and `docker save`s it into
`$OUT/k8s/images` which is bind-mounted at `/var/lib/rancher/k3s/agent/images` [k3s auto-imports
at agent startup → `imagePullPolicy: Never`, no registry]. CRDs are the CHECKED-IN generated ones
[after editing crdgen: `make -C integrations/operator crd-manifests`, or you test the old schema].
A `k8s-operator` runner installs the CRDs [`--server-side`: the role CRDs blow the 256KB
last-applied annotation] and rolls out the operator; modules add their own CR runner mounting
`{{ shared_scripts }}/k8s-apply-entrypoint.sh`. Both runners reuse the k3s IMAGE itself [kubectl +
a shell already inside, no extra pull, no skew]).
Plans today: `bots` (tbot+bound_keypair),
`oidc-caching` (generic_oidc + kubernetes + oidc_caching — each gated independently, so on a
target with only `kubernetes` generic_oidc SKIPs while the other two run),
`terraform` (terraform_bot + terraform_generic_oidc sharing one terraform-runner; the oidc module
gates out where generic_oidc isn't provided while terraform_bot still runs),
`docs` (agent-driven doc-follow tests; today just `docs_bound_keypair`),
`operator` (in-Kubernetes operator tests sharing one k3s + operator rollout — by far the most
expensive part of the setup; today just `operator_generic_oidc`).

### Backends (`lib/backend.sh`, `lib/backend/<name>.sh`, `harness/cluster.py::make_cluster`)
WHERE a cluster's containers run. Shell code never names docker: it calls `be <op> …`, which
dispatches to `be_<backend>_<op>`; the op contract is the header of `lib/backend.sh`, and
`backend_use` refuses a backend missing any op. A NEW cluster takes the target's `BACKEND=`
(default `docker`) and records it in `meta.env`; anything acting on an EXISTING cluster calls
`backend_for_cluster <id>` first, so a cluster is always managed by the backend that made it
(no `BACKEND` in meta.env = docker). Python mirrors it: `make_cluster` picks the `Cluster` by
the same meta field, and `Cluster.exec_argv` is the one place an exec is spelled (the agent's
MCP tool is handed it as `WORKBENCH_EXEC`). Backends today: `docker`, and `k8s`
(`docs/remote-kubernetes.md`), which runs a cluster as namespace `th-<id>` (translate →
`harness kube-up` applies wave by wave → `KubeCluster` execs in; the admin tbot is a pod
that `tctl`/`tsh` exec into; `up` publishes the state as ConfigMap `harness-meta`, so
another client can `attach` it; `forward` makes `127.0.0.1:$INGRESS_PORT` reach the host)
and publishes images with `crane append` of
deterministic per-binary layers (`harness layer-tar`, `harness/images.py`) onto a base,
side images on the in-cluster buildkitd, and artifact images, all content-keyed so the
registry is a cache shared by every client. **Every kubectl call is pinned** to the
kubeconfig + context recorded in the cluster's `meta.env` (`use_cluster` op; a k8s target
MUST set `KUBE_CONTEXT`). Never let a k8s code path fall back to the ambient kubeconfig:
the user's default one holds work clusters, and `teardown` deletes a namespace.
`crane`/`buildctl` are pinned and sha256-checked in `lib/tools.sh` and fetched into
`.cache/tools/` on first use. A component prebuild builds a side image with
`"$HARNESS_ROOT/bin/cluster" side-image <context> <tag>` (never `docker build`), so it
builds on whichever backend the render is for. A Dockerfile that COMPILES must
cross-compile (`FROM --platform=$BUILDPLATFORM`, `GOARCH=$TARGETARCH`): on an arm64 node,
buildkitd runs amd64 `RUN` steps under its bundled qemu-user, where Go crashes. Don't give
`ARG BUILDPLATFORM` a default (it overrides BuildKit's value). `lib/ingress.sh` is the
docker backend's own infra.

### CLI (`bin/cluster`, `lib/*.sh`)
`doctor` · `validate [module]` · `build <source>` · `up <module> <source> [--id]` · `run-plan <plan|module> <source> [--features a,b] [--version vNN] [--id]`
· `ls` · `attach <id>` · `extend <id> [hours]` · `forward [start|stop|status]` (the last three: k8s backend) · `logs <id> [svc]` · `admin <id>` · `tctl <id> …` · `tsh <id> …` · `web <id>` · `report <id>` ·
`share <run-bundle|id> [--public]` · `teardown <id|--all>`.
`<source>` is exactly one of `--repo <clone>` / `--package <tar.gz>` / `--binary <dir|teleport>`
(see Build); `--ent` is inferred for an enterprise package/binary, and then needs a license
supplied as `--license-file <pem>` / `HARNESS_LICENSE_FILE` / a line in `targets/<t>.env`
(all one knob — the flag exports the var), since there is no clone to take `e/fixtures/…` from.
`run-plan <plan|module>` gates each module on `requires_features`/`min_version`/`requires_repo` (SKIP with a
logged reason — no silent skips), composes the cluster up (or reuses an existing `--id`), runs any
**agent-driven** module's host step (`lib/agent.sh::run_agents` → `harness agent-run`, after the
cluster is healthy and before verify — a no-op for non-agent modules), verifies
every running module, and writes `runs/<ts>-<id>/`: a rich **`results.md`** (built by `harness
report-md` from the structured data — summary table; a cluster-setup section rendered from
`setup.json` as services/roles/tokens/bots TABLES with source links; node inventory; a per-module
check TABLE linking to anchored, untruncated proof sections; and — for agent-driven modules — a
dedicated **Agent findings** section rendering the agent's verdict as formatted, severity-sorted
issues [markdown preserved] + a steps list, with the raw JSON + transcript collapsed), per-module
`results-*.json`, the renderer's `setup.json` provenance manifest, the raw `console.txt`,
per-service `logs/`, and `rendered/` (compose + config + bootstrap + scripts). Leaves the cluster up.
Every report opens with a **Contents** list (sections, then each module's claims inline with
their verdicts, so the TOC doubles as an at-a-glance result). For a module with `claims:`, the
per-module section leads with a **claim summary table** (verdict · statement · N/M checks)
linking to one `#### Claim: <statement> — <verdict>` section per claim: the rationale, an
**Artifacts** line linking the scripts/resources involved, and only then the checks that serve
it — with preconditions collapsed separately as scaffolding. That ordering is the point: a
reviewer with no context reads what was proven and why before meeting a single verb.
`share <run-bundle|id>` publishes a bundle as a GitHub gist (`gh gist create`, secret by default;
`--public` opts in with a secrets warning): the brain (`harness gist-stage` → `harness/share.py`)
flattens the bundle (gists are flat — `rendered/config/x.yaml` → `rendered--config--x.yaml`) and
rewrites `results.md`'s relative links to gist per-file anchors (`#file-<slug>`; dir links demoted
to text), so the shared report stays navigable. Given a bare id it makes a fresh bundle first.

### Admin access (`lib/admin.sh`)
Teleport's **admin-action MFA** (v15+) blocks user-minted identity files but **exempts
bot identities**. So admin CLI access uses a privileged **bot**, not `tctl auth sign --user`
(that path can't satisfy the MFA requirement). `cluster admin <id>` creates a
`harness-admin` bot (roles `editor,access,auditor`) and a long-running tbot that writes a
renewable identity to volume `harness-admin-<id>` (+ a host copy at `state/<id>/identity`).
`cluster tctl`/`cluster tsh` run the cluster's own image (version-matched) with
`--identity` against `<id>-auth:3025` / the proxy — no login, no MFA. The **web UI is
break-glass** (`cluster web` mints an invite; the browser flow still needs a password and,
if the cluster enforces it, an MFA device).

## Invariants / gotchas (do NOT relearn)
- **`--ent` builds need a license or auth exits 1** ("Failed to load license file … /var/lib/teleport/license.pem").
  Supply one with **`--license-file <pem>`** (equivalently `HARNESS_LICENSE_FILE`, or a line in
  `targets/<target>.env` — the flag just exports the var, so there is one code path). A
  `--repo` run falls back to the clone's bundled test license
  (`$REPO/e/fixtures/license-all-features.pem`); an enterprise **package/binary** has no clone
  to fall back to and REQUIRES it (`--ent` is inferred from a `teleport-ent/` archive root or
  an "Enterprise" version string, so the license is needed even when `--ent` was never typed).
  The path is absolutized before it becomes a bind mount — a relative one would resolve against
  `state/<id>/` and mount the wrong thing. Render mounts it read-only at
  `/etc/teleport/license.pem` + sets `auth_service.license_file` (both gated on the render
  `--license-file` arg, so OSS runs are unchanged). Most modules test OSS
  `lib/*` code and run fine as OSS (the default); pass `--ent` only when you want the enterprise
  auth binary (e.g. exercising `e/…`).
- **All ports = the ingress port end-to-end** (proxy `web_listen_addr`, `public_addr`, agent
  `proxy_server`, ingress backend). A public_addr↔dial port split breaks agent reverse tunnels.
- **The ingress routes TWO SNIs per cluster**: the FQDN, and `<hex(fqdn)>.teleport.cluster.local`,
  which is what a native `tsh`/`tctl` with an identity sends over TLS routing
  (`api/utils/cluster.go` EncodeClusterName). With the FQDN alone the handshake dies with
  `EOF` (nginx) or Traefik's default cert. nginx needs `map_hash_bucket_size 256` for
  those keys: at the default 64 it refuses to start, `ingress_reload` falls back to a
  restart, and the shared ingress crash-loops for every cluster.
- **nginx SNI passthrough, not Traefik** — lima blocks the docker socket even for root
  containers, so label discovery is impossible. Route via `*.map` files + `nginx -s reload`.
- **Never verify TLS with macOS system `curl`** (LibreSSL → bogus 000 / "bad decrypt"). Use
  `python3`/`tsh`/an in-network `curlimages/curl` container. `curl --resolve` needs an IP, not a name.
- **`curl` globs `{}` (and `[]`) in URLs** — brace expansion is on by default, so a JSON query
  value like `?json=nested={"deep":"v"}` reaches the server as `nested="deep":"v"`, braces gone.
  Pass **`--globoff`**. This bites hardest in a NEGATIVE test: the agent is then denied because
  it never got a token, `node_absent` passes, and the test is green for the wrong reason — which
  is why op-agent-badnested asserts a denial with `log_count … ge 1` rather than the neutral
  `log_contains` (a SKIP would have hidden it).
- **`pipefail` + `grep -q`**: the harness runs `set -o pipefail`, so `docker logs X | grep -q RE`
  returns the producer's SIGPIPE (non-zero) on an early match — looks like "no match". Always
  capture first: `logs="$(docker logs X 2>&1)"; grep -qiE RE <<<"$logs"`. (assert_log_contains does this.)
- **East-west agents dial the FQDN** (via docker network alias), not the service/container name —
  the wildcard cert only matches `*.lab.<domain>`. Intra-cluster gRPC to `auth:3025` is fine
  (mTLS via the identity file's cluster CA, not the proxy cert).
- Editing `nginx.conf` then reload can hit a lima mount stale-read; `docker restart harness-ingress`.
  Adding/removing `*.map` + reload is fine.
- Scoped tokens need `TELEPORT_UNSTABLE_SCOPES=yes` on auth + tctl. An **unscoped** bot can create
  scoped tokens if its **classic** role grants `scoped_token` (the scoped authorizer wraps the
  unscoped checker) — no scoped_role_assignment needed.
- **A scoped token is JOINED by its Scope-Qualified Name `<scope>::<name>`, not its bare
  `metadata.name`** (the resource keeps the bare name + a `scope:` field; only the join
  reference is qualified — `token_name:` in an agent config, `onboarding.token` in a tbot
  config). Since "Namespace scoped tokens" (master `93db5e02781`, #68981, 2026-07-27; v18 via
  `487d16815b5` "Backport scoped IaC to v18", #69540, 2026-08-10) `lib/join/server.go`
  `getProvisionToken` routes anything that is NOT an SQN (`scopes.MaybeSQN`: no leading `/`, no
  `::`) to the CLASSIC token lookup ONLY. So a bare scoped name fails as **"token expired or
  not found"** — indistinguishable from a genuinely missing/expired token, which is why this
  read as "the RC is missing a scoped backport" when v18.11.0-rc.2 in fact had MORE scoped code
  than the module expected. Two traps in the failure mode: the module's last green scoped run
  predated the change by four days, and the module failed IDENTICALLY on v19 master (verified),
  so "works on my clone" would not have caught it; and the scoped NEGATIVE agent still PASSed
  `node_absent` — denied because its token wasn't found rather than because its claims
  mismatched, with only its SKIPped `log_contains` hinting at it (same shape as the `--globoff`
  trap above). Pre-#68981 builds (`teleport-b`/`teleport-e` today) want the bare name instead;
  `generic_oidc` renders the SQN from a `scope:` render var and is pinned to current
  master/`branch/v18` behavior.
- **Scoped BOT tokens cannot use the `token` join method** — `lib/scopes/joining/token.go`
  `strongValidateBotToken` refuses it outright ("`bound_keypair` should be used instead"), so a
  scoped bot joins via bound_keypair with a preset `spec.bound_keypair.onboarding.
  registration_secret` (set `recovery.mode: insecure`, or the default limit of 1 locks the bot
  out of re-joining after a container restart). A scoped NON-bot token (App/Node/Kube) may use
  `token`, but then **its secret is part of the join string, not the SQN**:
  `<scope>::<name>:<base64url-unpadded(secret)>` (`EncodeScopedToken`). Supply
  `status.secret` yourself — `maybeSetTokenSecret` only generates one when it is EMPTY, and
  validation rejects an empty one — otherwise the secret is random and unrenderable. The
  `| b64url` jinja filter exists for exactly this (`scoped_app_access` uses it) so the raw and
  encoded forms cannot drift apart; a mismatch surfaces as "token not found", i.e. as the
  invariant above rather than as a typo.
- **A scoped AGENT additionally needs `TELEPORT_UNSTABLE_AGENT_SCOPE_PIN=yes` on AUTH**, not
  just `TELEPORT_UNSTABLE_SCOPES=yes`: without it auth returns no pin and the joining agent
  exits with "set TELEPORT_UNSTABLE_AGENT_SCOPE_PIN=yes on main auth service to join a scoped
  app agent" (`lib/service/service.go` checkScopedAppJoin). An app is scoped because its AGENT
  is pinned (`lib/srv/app/server.go` stamps its own scope onto every app it registers), so
  there is no way to register a scoped app from an unscoped agent.
- **A scoped app must NOT set `public_addr`** (`validateScopedAppRegistration` rejects it) and
  its address is derived: `<32-char base32 hash of name+scope>.<proxy-host>`
  (`lib/scopes/app/appsqdn.go`). That is one DNS label deeper than `*.lab.<domain>`, so neither
  the wildcard record nor the wildcard cert covers it — reach such an app through a tbot
  `application-tunnel`, or with `curl -k --connect-to <addr>:443:<fqdn>:<port>` (verified
  working with the app output's client cert).
- **Route-to-app lives in the certificate SUBJECT, not in an X509v3 extension** — Teleport
  encodes it as pkix `ExtraNames`, so `openssl x509 -noout -subject -nameopt sep_multiline`
  prints one `<oid>=<value>` line each, no ASN.1 spelunking: app name `1.3.9999.1.10`, target
  scope `1.3.9999.2.34`, public addr `1.3.9999.1.6`, session id `1.3.9999.1.4`, scope pin
  `1.3.9999.2.24` (`lib/tlsca/ca.go`). Match the OID with an exact string compare: an OID is a
  prefix of its own siblings (`…2.3` vs `…2.34`) and its dots are regex wildcards.
- **`observation_equals` compares STRINGS** (`str(got) != expected`), so a JSON boolean arrives
  as Python's `True` and never equals `true`. Record presence as `"yes"`/`"no"`.
- **`instance.join`'s `role` is the joining identity ("Instance"), not the granted role** —
  that is the `roles` LIST, which the `audit_event` verb cannot match (it compares scalars).
  Select the agent by `token_name` instead; a scoped token's name is not secret so it is
  logged verbatim, where a classic token's is masked (`*******************p-agent`).
  Related: tbot's logger HTML-escapes quotes inside a wrapped error's user message
  (`app &#34;/scope::app&#34; not found`), so a regex containing the quoted name never matches.
- **Bootstrap race**: the auth healthcheck requires BOTH `/healthz` AND `/tmp/bootstrap-done`
  (touched by the shared `auth-entrypoint.sh` after applying `/bootstrap/*.yaml` + `bots.manifest`).
  Without it, a bot `depends_on: auth service_healthy` would start the instant teleport answers
  `/healthz` — before its user exists — and `tbot start` exits 1 on a failed initial join (no retry).
  Bootstrap is now declarative + shared: modules contribute `bootstrap/*.yaml[.j2]` (roles/tokens)
  + `bots:` (render.yaml), and one shared entrypoint applies them all — no per-module entrypoint.
- **Audit events are JSON on disk**: the shared `auth.yaml.j2` sets
  `teleport.storage.audit_events_uri: file:///var/lib/teleport/audit/events`, so the file audit
  backend writes NDJSON (one event per line) IN ADDITION to the text log. The `audit_event` verb
  reads it via `Cluster.audit_events()` (`find … -exec cat`, parse each line as JSON). Event field
  names are the JSON tags from `api/proto/.../events.proto` (source of truth): type=`event`,
  `code`, `success` (bool), `bot_name`, `method`, `token_name`, `impersonator`, `scope`, …. If the
  backend ever isn't emitting, `bot_joined` still works (text-log fallback), but a raw `audit_event`
  line FAILs — validate a new event's field names against a live run.
- **The lima docker daemon is ROOTLESS** (`docker info` → `Security Options: rootless`), aarch64,
  cgroup v2, with rosetta binfmt registered `F` (so amd64 works even in nested containers). This is
  why k3s-in-a-container needs four non-obvious things, each found by watching it die — full
  derivation in `docs/kubernetes.md`, but do NOT drop any of them: (1) a **kind-style cgroup v2
  nesting fix** in the entrypoint (move every pid to a leaf cgroup, then delegate controllers) —
  disabling `cgroups-per-qos` instead is a TRAP: the node goes Ready and every pod still fails with
  the same error from runc; (2) `--snapshotter=native` (no `mount.fuse3` in the image,
  overlay-on-overlay is refused); (3) `/dev/null` bound over `/dev/kmsg` + kubelet's
  `KubeletInUserNamespace` gate; (4) `--tls-san=<id>-k3s` so siblings can dial it by name.
- **Pods can't resolve docker container names** — CoreDNS forwards upstream, and `hostNetwork`
  doesn't help (kubelet still hands the pod a generated resolv.conf). Resolve the IP in a RUNNER
  container (where docker DNS works) and pin it into the pod with `hostAliases`. Pin the FQDN, not
  just `<id>-auth`: the wildcard LE cert matches it, so the operator gets real TLS with no
  `--insecure`. Only `nslookup` is available in the k3s image (no `getent`).
- **Web assets: check the EMBED ROOT, and never drop the embed tag.** `lib/build.sh` asserts
  `webassets/[e/]teleport` — exactly what teleport's `//go:embed` names — NOT its `app/`
  subdir. Checking `app/` rejected a tree that builds and boots fine: `make ensure-webassets-e
  WEBASSETS_SKIP_BUILD=1` leaves `app/` empty but writes `index.html`, which satisfies both
  go:embed and proxy startup. That fast path matters because a REAL asset build needs a full
  pnpm build plus an **llvm** toolchain for the ironrdp wasm step. Building WITHOUT
  `webassets_embed` is NOT an alternative — teleport's noembed stub makes the PROXY refuse to
  start ("the teleport binary was built without web assets"), so the whole cluster dies, not
  just `cluster web`. (Cost me a full run to learn: auth came up, loaded its license, generated
  every CA, then exited 1.)
- **TPM emulation (the `tpm` module).** Four things, each found the hard way:
  (1) lima's `tpm: true` is **qemu-only** (vz/krunkit have no swtpm wiring), so the harness's
  own vz `docker` VM can never have one; (2) lima starts `swtpm` against an EMPTY state dir and
  never runs `swtpm_setup`, so the guest gets a TPM with **no EK certificate at all** —
  verified as zero NV indices and zero persistent handles. You must manufacture state yourself,
  which is also the enabling trick: manufacturing it means you own the issuing CA and can
  therefore test EKCert verification; (3) the state file is `~/.lima/<vm>/swtpm/tpm2-00.permall`
  and can be dropped in **before first boot** (`limactl create` → mkdir + `swtpm_setup` →
  `limactl start`), so no boot/stop/reboot cycle is needed; (4) `swtpm_localca` shells out to
  **`gnutls-certtool`**, which is NOT macOS's `/usr/bin/certtool` (a different program with the
  same name). Also: `limactl list --quiet` is fatal when combined with `--format`.
- **`ekcert_allowed_cas` needs the ISSUER, not the root.** `lib/tpm/validate.go` verifyEKCert
  passes `Roots` only and builds no intermediates pool, so an anchor that is genuinely in the
  device's chain still fails with "certificate signed by unknown authority" if it isn't the
  immediate issuer. Manufacturer EK certs chain through intermediates too, so this is a
  real-world misconfiguration, not a swtpm artifact — the `tpm` module asserts it as its own
  case rather than treating it as a setup detail.
- **Colon-hex in generated YAML must be QUOTED.** An EKCert serial that happens to be all
  digits (`12:34:56`) is a valid YAML 1.1 **sexagesimal integer** and parses as `45296`, so an
  unquoted `ek_certificate_serial` silently pins a number instead of the serial. Same for a
  pure-digit `ek_public_hash`. Intermittent by construction — it depends on the serial the CA
  happened to issue — which is exactly why it's quoted unconditionally.
- **`tc`/netem WORKS in lima's rootless docker** — `--cap-add NET_ADMIN` (compose: `cap_add:
  [NET_ADMIN]`) is enough, because the container's netns is owned by the user namespace the
  capability is granted in, and `sch_netem` is present in the VM kernel. Three caveats. (1) A
  root qdisc shapes **EGRESS ONLY**: a `rate` on the client throttles its ACKs, not the bytes
  coming back, so a 2 MB download over `rate 256kbit` finishes in ~4s rather than the ~64s the
  number suggests. Shape the side whose traffic you care about, or both. (2) **Ingress shaping
  is out of reach** — it needs an `ifb` device, and `modprobe ifb` wants CAP_SYS_MODULE in the
  INIT namespace, which a rootless container does not have (pre-load it in the lima VM if you
  ever truly need it). (3) The teleport image has **no iproute2** (`lib/build.sh` installs only
  ca-certificates/curl/openssl/bash/jq), so shaping needs a separate small image; making that
  image OWN the netns and having the teleport container join it with `network_mode: service:`
  also removes the ordering race for free. See `workload_identity_slow_start`.
- **tbot's `debug: true` YAML key does NOT raise the log level** — `tool/tbot/main.go` builds the
  logger from the GLOBAL CLI flag (`setupLogger(globalCfg.Debug, …)`) before the config file is
  read, so DEBUG lines only appear with **`-d` on the command line**. Costs a whole run to spot,
  because everything else works and the lines you were going to measure are simply absent.
- **The `token` join method is SINGLE-USE** (auth deletes the token on redemption,
  `lib/auth/join.go`) and `embeddedtbot` stores state in memory (`destination.NewMemory()`) — so a
  restarted operator pod can NEVER re-join. Hence the Deployment has readiness but deliberately
  **no liveness probe**: self-healing would turn one stall into a permanently dead operator. A
  future module needing restart-survival wants a non-consumable method (`kubernetes`+`static_jwks`).

## Adding a module
(Full step-by-step + gotchas + checklist: `skills/teleport-cluster/references/authoring.md`.)
1. `modules/<name>/` with `module.yaml` (gating + `checks:`), `services.yml.j2` (fragment: its
   bots/agents), `render.yaml` (`components:`, `bots:`, vars), `config/*.j2`, and `bootstrap/*.yaml[.j2]`
   (roles + tokens; NO per-module auth-entrypoint — the shared one applies them). Optionally
   `prebuild.sh`/`checks.py`. For a bot-join module this is ~just the join config + `checks:` — copy
   `modules/tbot/`. To add a declarative verb: an impl in `harness/verify.py` `IMPLS` AND a `VerbSpec`
   in `harness/checks.py` (unit-test with a `FakeCluster`). Shared services (an IdP, a DB) go in
   `components/<name>/` and are pulled in via `components:`.
2. `cluster validate <name>` — catches typo'd verbs / bad arity / schema errors before you spin anything up.
3. Follow the per-cluster rules (auth named `${id}-auth`, wildcard cert, FQDN alias, all-ports=PORT).
4. `cluster up <name> --repo <clone>` to iterate; `cluster run-plan <name> ...` to gate+verify+report.
5. Copy `modules/tbot/` (simplest) or `modules/generic_oidc/` (agents + shared component) as a template.
   A multi-module `plans/<name>.yaml` composes several modules into one cluster.

## Roadmap (not yet built)

### Architecture / DX
- **Python brain — DONE (phases 1–4)**: YAML parsing, gating, `checks:` validation, the verifier,
  AND compose rendering all moved from grep/sed/awk/`lib/assert.sh`/heredoc-`render.sh` into the
  typed `harness/` package (pydantic + real YAML + jinja2 + a docker `Cluster` seam + pytest),
  called by the shell via `pybrain`. Asserts are structured (`{status,verb,args,msg}`) → JSON
  report; `lib/verify.sh` is a 6-line shim; all three modules are fully declarative (bash
  `checks.sh`/`render.sh` retired). **Extract-a-shared-base is DONE**.
- **Composition + shared components + multi-module plans — DONE**: a cluster is composed from a
  base scaffold + shared `components/` + one-or-more module `services.yml.j2` fragments (Python
  YAML-merge); bootstrap is declarative + shared (`bootstrap/*.yaml[.j2]` + `bots:` → one shared
  `auth-entrypoint.sh`). `oidc-server` extracted to `components/`; `plans/<name>.yaml` composes
  several modules into ONE cluster with per-module gating + one report. Verified live on
  `teleport-b`: all 3 modules pass, and `plans/bots.yaml` (tbot + bound_keypair) shares one auth.

### Coverage (new modules / deeper checks)
- **`kubernetes` module + `plans/oidc-caching.yaml` — DONE**: a `kubernetes` module joins bots via
  k8s SA JWTs from the shared `oidc-server` (`/k8s/token`), validated BOTH ways — `oidc` (fetch
  discovery+JWKS at join → the shared `oidc.CachingTokenValidator`, the backport's surface) and
  `static_jwks` (embedded JWKS). The oidc-server serves the wildcard LE cert (`-tls-cert/-tls-key`)
  at `oidc.<lab_domain>` so the kube `oidc` type (no custom-CA) trusts it with no CA install. SA
  tokens are pointed at via `KUBERNETES_TOKEN_PATH`; the static_jwks token is built at bootstrap by
  a hook (`bootstrap/hooks/*.sh`, JWKS fetched from the running oidc-server). Verified live: the
  full `oidc-caching` plan (generic_oidc+kubernetes) passes on teleport-b; on **teleport-e** (the
  actual v18 caching backport) `generic_oidc` correctly gates out (not in that backport) and the
  **kube module passes both types** — the caching backport doesn't break kube joining.
- **In-Kubernetes operator testing (`k8s-runner` + `operator_generic_oidc`) — DONE**: a disposable
  k3s runs as an ordinary compose service (no kind/k3d/minikube, no host kubectl/helm), so
  `teardown` already collects it and concurrent runs coexist. The operator is cross-built CGO-free
  from the clone, side-loaded as an image tarball, and rolled out against the Teleport cluster next
  door on the docker network. Found the crdgen google.protobuf.Struct nested-value bug it was
  written to find (9 PASS / 3 FAIL on the broken schema), and has since been widened into the
  regression guard for the fix: all three Struct sites (classic + scoped provision tokens,
  WorkloadIdentity `extra_claims`), with nested matching proven ENFORCED and not merely stored.
  28/28 on `~/projects/teleport` v19 master with the fix in place; 27/27 on the v18 backport
  after RFD 328 bounded the scoped case to a decode (see the module entry above). Design + host
  requirements: `docs/kubernetes.md`. NEXT for this surface: deletion/adoption semantics; a
  SCOPED operator deployment (second operator + scoped join token) to restore the scoped
  round-trip and let a scoped agent join via an operator-created scoped token; asserting a
  nested `extra_claims` value reaches an ISSUED
  JWT-SVID rather than only the stored resource (needs a bot + a workload-identity-jwt output);
  and — if a module ever needs an operator that survives a pod restart — the
  `kubernetes`+`static_jwks` join method instead of single-use `token`.
- **More join methods**: `github`, `iam`/`ec2`, `azure`, etc. — each ~ a `services.yml.j2` fragment
  + `bootstrap/` + `checks:` now that composition + shared components exist.
- **Deepen `tbot`**: `application` is DONE (`scoped_app_access` covers the output AND the
  application-tunnel, with real traffic to an httpbin and the written cert re-used against the
  proxy). `workload-identity-api` is DONE twice over — `workload_identity_sds_override` on the
  SDS side, `workload_identity_slow_start` on a degraded link. The netem rig the latter
  introduces is generic (shaper owns the netns, teleport container joins it), so ANY module can
  now ask "does this survive a bad network?"; the obvious next users are join methods with their
  own timeouts and the reverse-tunnel path. Still open: `ssh`, `kubernetes`, `database` outputs with artifact + usability checks;
  the UNSCOPED application path as its own module (today it appears only as the control in
  `scoped_app_access`); `application-proxy` once it gains scope support (the module asserts its
  refusal, so that check flips when it does); and exercising the `tsh_ssh` primitive end-to-end
  by joining a target SSH node and proving the bot identity can actually `tsh ssh` into it
  (needs a node + login RBAC — the primitive exists but no module uses it yet).
- **Scoped coverage** beyond generic_oidc as scoping expands. App access is DONE
  (`scoped_app_access`: scoped App agent + scoped bot + scoped role `app:` block). Next likely:
  scoped database/kube access from a bot, and a scoped app reached by a HUMAN via `tsh` (which
  needs the derived hash address to resolve — see the scoped-app-address invariant).

### Build / deploy
- **Remote Kubernetes backend — DESIGNED, host infra BUILT, phases 1–5 DONE, 6 IN PROGRESS**: run test
  clusters in namespaces on a remote k3s reached through Teleport, so the harness works
  from docker-less Teleport Beams microVMs and test clusters stay reachable from both Beams
  and the laptop. Design + phases: `docs/remote-kubernetes.md` (compose stays the authoring
  format; a translator renders k8s; images via crane/buildkitd into an in-cluster
  registry; one `127.0.0.1:9443` forwarder per client → Traefik SNI). Host: Fedora CoreOS +
  self-updating k3s from `infra/` (`infra/README.md`: bring-up, verified checks, gotchas);
  the dev stand-in is the lima VM `harness-k3s` (`infra/lima/`). amd64 images run on an
  arm64 node under Rosetta ONLY as single-platform manifests, never an index (§4).
  Phases 1–5 DONE (backend seam, translator, image publishing, end-to-end: `bots` and
  `oidc-caching` give docker's verdicts check for check, and cross-client access:
  attach/admin/tsh/web/extend/teardown from a second client). Phase 6 (breadth) IN
  PROGRESS. **Resume from "Current state and handoff" at the top of
  `docs/remote-kubernetes.md`**: the phase table, the parity matrix, findings needing a
  decision, next steps, and how to rebuild the dev setup on a new machine.
- **Run from a prebuilt artifact (`--package` / `--binary`) — DONE**: a release tarball or a
  directory of binaries is a first-class source alongside `--repo` (see Build). Verified live:
  `run-plan oidc-caching --package teleport-v18.11.0-rc.2-linux-amd64-bin.tar.gz --features
  generic_oidc,kubernetes` — image ready in ~15 s with no Go toolchain, version auto-detected
  as v18.11.0-rc.2, **52/52 PASS** across all four modules. Its first run failed every SCOPED
  generic_oidc case, which looked like a missing v18 backport and was the opposite: the RC had
  the NEWER scope-qualified-name join addressing and the module predated it (see the SQN
  invariant above; the module failed identically on v19 master, and passes on both since).
  NEXT for this surface: a URL for `--package` (download + cache), and `--package` for the ent
  tarball once a license path is settled (ent-ness is auto-detected from the archive root, but
  `HARNESS_LICENSE_FILE` is then required).
- `--target homelab`: enterprise amd64 binary + the scp/systemctl swap one-liner for the
  long-lived homelab cluster (the builder already supports `ent`).
- **Worktree-based build isolation — DONE**: `build_image` asks `git rev-parse --git-dir`
  instead of testing for a `.git` DIRECTORY, so a `git worktree` (whose `.git` is a FILE) is
  a valid `--repo`. Nothing else needed changing — rev-parse resolves and `go build` already
  passes `-buildvcs=false`. This is how `bound_keypair_status` was negative-controlled against
  its pre-fix commit without disturbing the clone's checkout. Copy the gitignored `webassets/`
  (~8 MB) into the worktree first, or the build dies on the prebuilt-assets check.

### Access / TLS / DNS
- Admin CLI via a privileged bot identity is **DONE** (`cluster admin/tctl/tsh`). Remaining
  **web-UI break-glass polish**: optional per-cluster MFA relaxation
  (`cluster_auth_preference.second_factor: off/optional`) so browser login is password-only,
  and/or a passwordless dev-login helper. (Fully headless *web* user seeding is impossible —
  password is only set via the invite flow — so the bot-identity CLI stays primary.)
- `bound_keypair` join for the admin bot (currently token method) as a hardening option.
- **TLS provider**: `mkcert` offline fallback (no domain / air-gapped).
- **Access providers**: cloudflare-tunnel for public access; offline `.test` + dnsmasq DNS
  provider (today relies on the public `*.lab.<domain>` → 127.0.0.1 wildcard record).

### Acceptance goal — DONE
- **The v18 caching-OIDC backport** was driven through the harness (the original motivation):
  `run-plan oidc-caching --repo ~/projects/teleport-e --features kubernetes --version v18` — the
  kube `oidc` + `static_jwks` bots join against the backport's shared caching validator (PASS), and
  `generic_oidc` gates out (that join method isn't in this backport — the harness surfaced it as a
  loud `unknown join method` when `--features generic_oidc` was wrongly passed). On
  `~/projects/teleport-b` (generic-oidc-impl prealpha) the full plan (generic_oidc+kubernetes) passes.
  NOTE the correct `--features` per branch: teleport-e has `kubernetes` (not `generic_oidc`).
