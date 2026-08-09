# Workspace fabric plan

Status: accepted direction; incremental implementation.

## Decision

Keep one Kmacs server per workspace as the execution and live-editing
boundary, but present all servers as one fluid user environment. Switching to
another project or an agent's worktree must feel like selecting a buffer or
tab, not like administering a server, socket, viewer, or tmux window.

The server boundary owns the state that benefits from unambiguous lifecycle,
authority, and failure isolation:

- live buffers, selections, undo, transactions, and marks;
- language servers, jobs, terminals, and filesystem watchers;
- agents, capability profiles, proposals, and workspace-local activity;
- the workspace identity, roots, repositories, and worktrees.

The server is not automatically the persistence boundary for durable user
knowledge. State has an explicit scope:

```text
client       selections, modes, transient menus and layout focus
workspace    live buffers, marks, undo, LSP, jobs, agents and transactions
repository   durable notes, saved investigations and repository bookmarks
user/global  shared registers, recent workspaces and explicitly global notes
```

## Product model

The user sees a workspace fabric:

```text
Kmacs environment
├─ main worktree
│  ├─ human context
│  └─ reviewer-agent
├─ feature/auth
│  └─ auth-agent — working at auth/session.c:184
├─ feature/parser
│  └─ parser-agent — waiting for review
└─ bugfix/cache
   └─ no active agent
```

Each entry resolves to a stable workspace identity, server socket, repository
and worktree. Host placement is metadata owned by an adapter, never workspace
identity itself.

Two actions remain distinct:

- **Switch to workspace** restores the human's last context in that workspace.
- **Follow agent** switches to the workspace and visits the agent's live
  location without replacing the human's remembered return context.

Per-human, per-workspace context should eventually retain the last buffer,
selections, layout, active investigation, ibuffer projection and last followed
agent.

## Seamless switching contract

Selecting a workspace or worktree should:

1. discover an existing same-owner server or start one from trusted workspace
   configuration;
2. focus an existing viewer or create/attach one;
3. ask the configured host adapter to focus the corresponding window;
4. restore the requesting human's workspace context;
5. optionally follow a selected agent after restoration;
6. require no manual socket, process, or tmux management.

The switcher should rank and label entries with actionable state:

- repository, branch and worktree path;
- active agents, status and current location;
- modified buffers and Git dirtiness;
- pending proposals and review requests;
- latest build/test result and recent activity;
- whether a server and viewer are already live.

The normal worktree flow remains one command from the Git status extension:
list, create or select a worktree, discover/start its workspace server, and
activate it through the same fabric.

## Host adapters

Tmux is the initial durable terminal adapter, not an architectural dependency.
The workspace layer emits an abstract request to activate a workspace identity.
Adapters may implement it by:

- selecting or creating a tmux window;
- selecting a kitty or WezTerm surface;
- reconnecting the current terminal viewer;
- opening another terminal or graphical window.

Renaming or reordering host windows must not break workspace discovery.

## Cross-workspace continuity

Ordinary copy registers stay local and fast. The explicit shared-register bank
provides deliberate cross-server values. Marks stay workspace-local because
they rely on live versions and transaction history; a portable location is a
different bookmark type with weaker path, symbol and text anchors.

Sidecar note buffers become local views of durable note records. A portable
note needs a stable ID, scope, repository identity, relative path, optional
symbol/text anchor, optional commit/branch context, content and relations.
When opened in another worktree, its anchor reports one of:

```text
attached   exact anchor found
relocated  recovered from semantic or text context
ambiguous  several targets match
detached   target is no longer present
```

Repository-scoped notes should be visible in every worktree of that repository.
External or generated targets default to workspace scope unless they expose an
underlying repository identity. Saved investigations follow the same model:
live nodes retain rich workspace anchors, while exported nodes degrade to
portable repository/path/symbol/text anchors.

Shared storage should be a small owner-only service or filesystem database,
not a global editor server. Workspace servers subscribe to the scopes they are
allowed to see.

## Cross-workspace operations

The fabric should support useful read and coordination actions without a full
viewer switch:

- search and preview buffers across servers;
- inspect an agent's location, diff, status and messages;
- view pending proposals and test/build state;
- copy a remote location into an investigation;
- send a note or task to an agent;
- compare two worktrees;
- explicitly import/export investigation nodes.

Editing remains attached to the owning workspace so transactions, LSP routing
and authority remain unambiguous.

## Lessons from Emacs and Neovim

Emacs and the common single-process Neovim model provide valuable freeform
continuity: global buffers and registers coexist while the current buffer's
path implicitly selects a project and LSP connection. Their cost is that
project, process and plugin ownership is often diagnostic rather than central.

The multi-process Neovim-plus-tmux model provides clean worktree isolation but
leaves registers, notes, discovery and switching fragmented. Kmacs adopts that
clean internal boundary and supplies the missing fabric as a first-class editor
facility.

Every relevant Kmacs surface should make this chain inspectable:

```text
buffer → workspace → repository/worktree
       → LSP clients → agents → jobs
       → notes/investigations
```

## Incremental implementation

1. **Implemented, first form.** Enrich the existing session advertisement with
   repository/worktree identity, explicitly role-tagged agents, activity,
   modified/proposal counts and host metadata. Structured JSON round-trips
   through the owner-checked registry while legacy display strings remain
   readable.
2. **Implemented, first form.** Upgrade the workspace switcher into a
   context-preserving workspace/agent picker while retaining injected
   discovery and activation providers. Each completed request records the
   identity's buffer, oriented selections, mode, active investigation and
   ibuffer grouping; reconnect restores them. Workspace and agent rows invoke
   distinct switch and follow providers so following does not overwrite the
   saved human return context.
3. **Implemented, first form.** Add a tmux adapter that focuses a stable
   advertised target, falling back through workspace identity and socket name.
   Missing windows delegate to a trusted creation provider, agent following
   has a separate trusted provider, and registry bytes are never executed as
   launch commands.
4. **Implemented, first form.** Add Git-status worktree discovery, explicit
   trusted creation and fabric activation. Porcelain worktree paths join to
   structured session advertisements; running worktrees use the normal
   context-preserving switch path and inactive ones delegate to host policy.
5. **Implemented, first form.** Add cross-server buffer and agent previews,
   then remote-buffer activation. Advertisements expose buffer name, path and
   modified state; picker actions re-resolve fresh advertised metadata before
   delegating activation to trusted host policy and preserve return context.
6. **Implemented, first form.** Make sidecar notes durable with explicit
   workspace/repository/global scope and worktree-aware anchor recovery.
   Identity-checked JSON uses the owner-only atomic store; repository anchors
   pair the common Git directory with a worktree-relative source path.
7. **Implemented, first form.** Persist and export investigations using the
   same repository identity and anchor model. Versioned JSON imports with fresh
   node IDs and remapped relations; source paths relocate beneath the current
   worktree while retaining selections and generic metadata.
8. **Implemented, first form.** Add a cross-workspace dashboard for attention,
   proposals, builds and tests. Trusted local policy publishes normalized
   status snapshots; the dashboard sorts actionable workspaces first and uses
   the normal context-preserving activation path.

The acceptance standard is deliberately experiential: moving among several
agent-owned worktrees should be easier than changing projects in a traditional
single-process editor, while ownership of every LSP, job, agent and edit stays
clear.
