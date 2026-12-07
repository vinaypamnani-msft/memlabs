# MemLabs Copilot / MCP operations

Use MemLabs from an ordinary VS Code/Copilot session without granting the
editor administrator rights or write access to privileged scripts.

## Non-destructive RSA PKI test domain

`memlabs_deploy_pki_test_domain` creates a fresh Server 2025 DC/Enterprise CA
and one Server 2025 domain member, without installing ConfigMgr. Supply a new
`domain`, `prefix`, unused prepared `network` (for example `10.220.205.0`),
`keyLength` of `3072` or `4096`, and `confirm: true`.

All existing lab VMs must already be Off. The selected internal /24 must have
an existing gateway/NAT, blank ownership note, and one Running DHCP appliance
that already owns the scope and adapter. No existing lab VM may be attached.
The operation claims only that switch's note under the host lease; it never
creates/rebuilds networking, restarts DHCP, or deletes/rebuilds existing VMs.
Names, storage and domain collisions fail rather than adopting existing data.
Failures retain newly created artifacts for diagnosis; there is no blind replay.
The private plan retains existing VM storage-field bindings, virtual disk
capacities, disk-parent, checkpoint, adapter
and metadata fingerprints. Native provisioning writes both new VM IDs and
configuration/storage/network bindings while its lease is held. Those receipts
are checked before any template mutation and again before success; names and
mutable VM notes alone are never creation authority.

Poll the returned operation ID. Success requires Phase 11 and independent
readback of the configured CA service's certificate (including its configured
thumbprint, CA constraint and validity) and all three distinct template minimum sizes. The domain
member receives enrollment permission for the web and DP templates as well as
normal client autoenrollment. The result explicitly reports
`certificateIssuanceVerified: false`: separately validate real leaf key sizes,
the native 3072-bit request resource, DP PFX export and idempotent reruns.

This capability requires an explicit protected-worker upgrade and MCP adapter
reconnection. It never falls back to destructive lab replacement or elevation.

## Privileges and startup

| Component | Runs elevated? | Responsibility |
| --- | --- | --- |
| VS Code and Copilot | No | Discover tools and request explicitly authorized operations |
| Local stdio MCP adapter | No | Validate arguments and connect to the account's authenticated named pipe |
| Protected MemLabs worker | Yes | Execute fixed operations with host-wide coordination and independent postconditions |

Hyper-V Administrators membership permits Hyper-V management without an
administrator token, but does not grant every filesystem, mounting, networking
or deployment permission. The elevated worker owns those privileged steps.
There is no need to loosen VM storage ACLs, elevate VS Code, or install an
always-running service.

From MemLabs **Tools**, select **Start Copilot / MCP Control** and approve
Windows elevation. Alternatively, from the repository root:

```powershell
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Status
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Stop
```

For automation that must never launch an administrator process:

```powershell
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -NoElevation
```

Start reuses a responsive approved worker, including a busy worker, **before**
hashing checkout code or cached media. A different checkout does not require
restarting that worker. `-NoElevation` fails explicitly if no worker is running;
it never falls back to UAC, a direct elevated runner, or altered permissions.
Initial controller installation/startup remains a separate administrator action.

The host requires 64-bit PowerShell 7.4+ and prepared Hyper-V/domain
infrastructure. Startup approves an immutable code/media snapshot and seals
deployment credentials separately. Large cached images can delay the UAC
prompt while fingerprints are prepared.

Once the worker is running, accepted MCP operations, including guarded deletion,
do **not** require another UAC prompt. Windows restart or an explicit worker
Stop requires another explicit Start. Closing the MemLabs UI does not cancel
an accepted operation.

Start registers `memlabs` in `.vscode\mcp.json` and `.mcp.json` when missing,
preserving other servers and native trust/tool approvals. Accept VS Code's
normal trust prompts. Use **MCP: List Servers** to restart the adapter when
needed. Ready means the worker is responsive, not proof of client activity;
the status panel separately reports the last observed MCP request.
Multiple adapters can connect; their per-account trace writes are serialized.
This does not relax the single-mutation host lease or busy-worker rules.
The adapter verifies the installed release's protected receipt and every
approved file hash without requiring its own older file catalog to equal the
worker's newer catalog. Privileged entry points still require their exact
release catalog. Unsafe filenames, duplicate entries and changed bytes fail.
If an adapter loaded before this compatibility fix reports an unexpected
package file set while a fresh client succeeds, reconnect **only the MCP
adapter**. That is unelevated client maintenance, not a reason to Stop/Start
the privileged worker or request another UAC prompt.
Multiple idle MemLabs menus and persistent `-NoExit` launcher instances are
allowed during lease-coordinated work. A configuration-free launcher is not
proof that a deployment is active. Explicit legacy deployment/phase/child
invocations and unclassified encoded PowerShell still receive conservative
checks; an active mutation lease always blocks a second mutation. Never close
an idle launcher, kill another process, or remove a lease merely to force work
through coordination.

Native startup preparation and deployment hold a shared activity handle:
multiple native deployments can still run together. The configuration menu
releases that handle while idle and reacquires it before honoring **Deploy
Now**. MCP lab mutations require exclusive access to this same activity gate
as well as their existing host mutation lease, through postconditions and
failure diagnostics. Starting control itself does not interrupt native work.
Menus already running pre-update code may remain open idle, but must be
relaunched before deploying to load this coordination protection.

## Tool reference

All tools have closed schemas: undeclared arguments are rejected.
General PowerShell is accepted only by the explicit VM-scoped guest command
tool below, never as elevated host code. No tool accepts host executables,
credentials, arbitrary host file paths or force flags.
The lab tools are available to **any agent**; MemLabs Live Ops is optional.

| Tool | Arguments | Behavior |
| --- | --- | --- |
| `memlabs_status` | None | Worker readiness, current operation/progress, last result and observed MCP activity |
| `memlabs_list_vms` | Optional `offset`, `limit` (1-100) | Local VM IDs, names and power state; no guest notes/passwords |
| `memlabs_start_vm` | `vmId` | Start one Off VM |
| `memlabs_stop_vm` | `vmId`, `confirm: true` | Gracefully stop one Running VM; never force power off |
| `memlabs_deploy_domain_member` | `domain`, `computerName`, `confirm: true`; optional `resumeOperationId` | Fixed Server 2025 domain-member provisioning or exact-owned failed-VM recovery |
| `memlabs_delete_vm` | `vmId`, `creationOperationId`, `confirm: true` | Permanently remove one eligible Off VM and its exclusive storage |
| `memlabs_prepare_lab_replacement` | `retireVmIds`, new `domain`, `prefix`, `siteCode`; optional `profile` | Prepare an approved fixed profile and exact whole-lab retirement plan; no VM shutdown/deletion |
| `memlabs_replace_lab` | `planId`, `confirm: true` | Irreversibly retire the exact prepared targets, preserve DHCP and provision the new fixed-profile domain |
| `memlabs_verify_lab` | `sourceOperationId` | Read-only re-verification of an existing privately proven DP fixture lab; never redeploys or rewrites the original operation |
| `memlabs_dp_staging_experiment` | `referenceOperationId`, fixed `step`, `confirm: true` | One guarded no-restore DP experiment step; fresh 512-MiB content, at most 2 GiB aggregate real filler per exact fixture F: volume, immutable ownership ledger and tracked cleanup |
| `memlabs_get_operation` | `operationId` | Running/recent operation and verified final outcome |
| `memlabs_get_diagnostics` | `operationId`; optional `limit` (1-20, default 10) | Read-only, bounded, redacted structured diagnostics for this account's operation |
| `memlabs_run_vm_command` | `vmId`, `script`, `postcondition`, `intent`, `mode`, `confirm: true`; optional `timeoutSeconds`, destructive `expectedLoss`/`recoveryPath` | General PowerShell/SQL/files/services/DSC inside one exact running VM through the protected worker and host lease; never elevated host script execution |
| `memlabs_vm_checkpoint_set` | `action`, `confirm: true`; Create: `vmIds`; Restore/Remove: `checkpointSetId`, `expectedLoss`, `recoveryPath` | Offline, coordinated checkpoints with a private per-account ownership receipt; exact-set restore/remove only, through the shared lease |

Inventory and power controls are host-wide, not per-domain isolation.
Deployment and deletion have the additional ownership/profile restrictions
below. A busy worker rejects another mutation and Stop; it continues to
serve status, operation and diagnostic queries.

## General guest work from any agent

### Recoverable offline checkpoint sets

With the 1.8 worker, `memlabs_vm_checkpoint_set` creates an owned set for 1-16
exact existing VMs. It gracefully shuts down every selected Running VM before
capturing any checkpoint, then restores the original Running/Off states.
Domain controllers start first, site/SQL roles next. Running means power state,
not proof that AD, SQL or ConfigMgr has finished starting; verify guest readiness
before the next step. Do not select unrelated lab VMs or run workloads concurrently.

For AD labs, verify SYSVOL/NETLOGON availability on the DC and secure channels on
the members after restore. Native SYSVOL recovery can finish after the services
show Running. If a member still reports no logon server once DC/DNS readiness is
proved, inspect its Netlogon state; do not jump to password resets or domain
rejoins. Any required service recovery still uses the guest broker and lease.

Restore accepts only the private `checkpointSetId` returned by Create and
discards all later changes in those selected VMs. It rechecks every exact
VM name/storage/checkpoint identity before shutdown and verifies each applied
checkpoint ID and saved power state afterwards. Remove deletes only the exact
owned checkpoints, without including child checkpoints or restoring data.
Neither action can adopt an old automatic/manual checkpoint. Both require
explicit expected loss/recovery text and confirmation.

Native Hyper-V commands run synchronously under the host-wide mutation lease.
Do not terminate the worker while capture, restore or merge is pending.
Every restored checkpoint ID is verified while the entire set is still Off,
before starting any member. Receipts leave Ready before restore/removal begins;
a partial restore cannot authorize another Restore as though it had succeeded.
Failures retain the private receipt, exact partial checkpoint IDs and VM states;
guests may remain Off rather than automatically booting a partly restored set.
Inspect the failed operation before deciding recovery. A Ready receipt is
required for restore, including after a worker upgrade; paths/IDs are privately
derived, never client-supplied host paths. Restoring a set does not roll back
the host worker, its journal, or other VMs/external systems.
Removal progress is persisted per checkpoint. After a partial removal, an
explicit Remove can finish only the remaining receipt-proven IDs; missing
entries are not replaced by other checkpoints. If receipt writes fail after
capture, preserve the returned exact snapshot IDs and persistence error for
administrator recovery rather than adopting an unowned checkpoint.

Dedicated lab VMs do not require a special agent, a deployment ownership receipt,
or per-operation UAC. Use `memlabs_run_vm_command` with the exact ID returned by
inventory. It uses the worker's privately sealed MemLabs guest account, resolving
the domain from VM notes when present. Credentials are never accepted from or
returned to the client. A running Windows guest must support PowerShell Direct
and the approved MemLabs account; unavailable authentication is an explicit error.

Example: run guest SQL using ordinary PowerShell and `System.Data.SqlClient`,
then independently query the expected outcome in the postcondition. Files,
registry, services, DSC, diagnostic collection and other guest administration
use the same route. Do not put credentials in scripts or return secrets.

```json
{
  "vmId": "11111111-1111-4111-8111-111111111111",
  "script": "$env:COMPUTERNAME",
  "postcondition": "[bool](Get-Service -Name WinRM -ErrorAction Stop)",
  "intent": "Observe guest identity and verify guest service access",
  "mode": "Mutate",
  "confirm": true
}
```

Arbitrary guest scripts are not provably read-only: even an observation uses
the serialized mutation lease. `mode` is `Mutate` or `Destructive`; the latter
also requires explicit loss and recovery descriptions. Neither may bypass an
active lease, native deployment gate, or busy worker.

The postcondition runs separately in the same exact VM and must emit exactly
one Boolean true. Empty, multi-record, non-Boolean, false, failed and timed-out
checks do not produce success. PowerShell errors and a final nonzero native
exit code fail the request; scripts with multiple native commands must check
each native exit code explicitly. Work must finish synchronously: do not launch
detached guest jobs/processes and return before the intended postcondition.
Timeout attempts both stop and forced removal while coordination is held.
If cancellation is unconfirmed, the worker stays Busy and retains the lease
until the remoting job reaches a terminal state; it must not admit another
mutation. Inspect the guest, not the lease owner, if cancellation stalls.
Cancellation cannot undo already performed mutations or detached external effects.

Each phase defaults to 120 seconds (configurable 1-1200). Scripts are limited
to 32,768 characters, postconditions to 8,192, and returned text to 32,768.
If output exceeds the bound, **all command text output is withheld** with
`outputTruncated: true`; request smaller pages instead of treating it as complete.
Objects use bounded JSON rather than PowerShell's abbreviating/wrapping display
formatter; structured string values and keys are redacted before rendering.
Known worker credential text is redacted from untruncated output/errors; this
is not a general classifier for every secret a guest script could print.
After final JSON rendering, record joining and error bounding, any residual
literal credential match is withheld with `outputWithheldForRedaction` or
`errorWithheldForRedaction`, including credentials overlapping redaction markers.
Publication failure after verified execution retains `executionSucceeded`,
postcondition evidence and the successful coordinator's journal correlation;
it does not mean the completed mutation was rolled back.
Only hashes/operation identities, not submitted script bodies, should be used
in diagnostics. The transport's existing frame limits still apply.

This capability requires a 1.7 guest-capable protected package. A running 1.6
worker reports an explicit upgrade-required error; clients do not elevate,
restart it or weaken ACLs. Installing changed privileged bytes remains a
separate administrator-approved update. Once installed, any ordinary agent can
use the operation without further UAC prompts.

## Deploy and recover a domain member

Example tool arguments; replace the example domain with an existing lab:

```json
{
  "domain": "example.test",
  "computerName": "CLIENT01",
  "confirm": true
}
```

The existing domain prefix is added to the unprefixed computer name. The fixed
profile is Server 2025, DomainMember, 4 GiB startup RAM, 2 CPUs and TPM.
Existing names/directories are refused, not rebuilt. Domain networking,
DHCP and the existing DC must already be prepared.

Keep the returned **original creation operation ID**. Poll
`memlabs_get_operation` using its `operationId`. Success means Phase 11 and an
independent guest domain-membership check passed, and existing VM identities,
states and uptime were preserved. A Running VM alone is not provisioning
success.

On failure, call `memlabs_get_diagnostics`. A failed VM is retained. To resume,
call the deployment tool with the same domain/name, explicit confirmation and
the **original** creation ID in `resumeOperationId`. The worker requires its
private configuration and ownership receipt, rechecks the exact GUID under the
host lease and continues at Phase 2 without rebuilding.

Older failures without a private receipt require a separate administrator
approval of the exact retained identity. MCP cannot grant that approval or
adopt arbitrary existing VMs.

## Permanently delete an MCP domain member

**Deletion is irreversible. It removes the VM registration, exclusive virtual
disks, checkpoint data and files inside its dedicated VM directory. MCP does not
make a backup or provide Undo.** Explain the exact target, expected loss and
recovery path to the user before requesting confirmation.

1. Use inventory to obtain the exact current VM GUID.
2. Obtain the original **new-VM deployment** operation ID, not a later resume or
   power operation. Successful and failed original deployments are eligible
   only when their private ownership receipt proves the exact current VM.
3. If Running, explicitly confirm `memlabs_stop_vm` and poll until its graceful
   shutdown succeeds. Deletion requires **Off**; it will not force shutdown,
   terminate a worker process or repair a stuck VM.
4. Confirm permanent data loss, then call `memlabs_delete_vm`. Example IDs below
   are placeholders:

```json
{
  "vmId": "11111111-1111-4111-8111-111111111111",
  "creationOperationId": "22222222-2222-4222-8222-222222222222",
  "confirm": true
}
```

5. Poll the returned deletion operation ID. Success requires independent VM
   and directory absence and preservation of all other VM identities, power
   states and uptime.

The worker checks the authenticated account's private receipt, original
configuration hash, exact VM name/GUID, unchanged DomainMember profile and
original storage locations. Running/in-progress VMs, domain controllers,
infrastructure and arbitrary existing VMs are not deletion targets. It checks
registered VMs, checkpoints, ISO/floppy attachments and VHD parent chains for
storage dependencies.
External target disks, shared storage, junctions and other reparse points are
refused. These checks run again inside the destructive host lease.

Deletion does **not** remove AD computer objects, DNS records, ConfigMgr device
records, shared DHCP resources or private deployment diagnostic/media
workspaces. Those are separate cleanup scopes, not hidden side effects of VM
deletion. Keep any separately maintained backups or exports under their own
recovery policy.

An unregistration failure cannot proceed to directory deletion. If storage
cleanup fails after unregistration, the result reports failure and whether the
VM was removed. Inspect diagnostics/inventory before administrator-controlled
recovery; MCP does not roll back partial deletion or force another attempt.
If the private final-result write also fails, the overall result is Failed with
`code: ResultRetentionFailed`. The response preserves `mutationSucceeded`,
`vmRemoved`, the measured postcondition, original mutation error and journal
correlation. Keep that response before worker exit; retention failure does not
undo a physically completed deletion, and is not permission to replay it.
Likewise, a late journal or lease-release recording error remains an overall
failure, but `postconditionMeasured`, `postconditionPassed`,
`mutationSucceeded` and `coordinationSucceeded` distinguish verified physical
deletion from coordination finalization failure.

## Replace a complete lab with ConfigMgr 2609 and PKI

This is a separate capability from single-domain-member deletion. It is not an
arbitrary configuration runner, domain-removal command or filesystem cleanup.

1. Inventory all VMs and explicitly agree on every retirement GUID. The fixed
   profile requires **every non-DHCP VM** to be selected, including all VMs in
   the old domain when its DC is selected. Exactly one proven Running DHCP
   appliance must remain. Shared infrastructure cannot be included.
2. Call `memlabs_prepare_lab_replacement` with those GUIDs, a **different** DNS
   domain, a 2-8 character prefix ending in `-`, and a nonreserved site code.
   Example configuration fields are `domain: "cm2609.lab"`, `prefix: "CM-"`,
   `siteCode: "P01"`.
3. Poll its returned operation. Preparation copies and verifies approved code,
   credentials and media privately, checks exclusive storage dependencies,
   validates the complete repository configuration and measures the signed
   ConfigMgr setup build from a temporary read-only ISO mount under the host
   lease. The result must contain one positive integer build and one version
   string; mount-cleanup output is discarded, and malformed media evidence
   cannot authorize teardown. It does **not** stop/delete existing VMs.
4. Review the returned exact targets, paths, permanent loss, recovery statement,
   new VM names, media build and expiring `planId`. Explain that old guest
   contents and checkpoint data will be lost, with no backup or Undo.
5. After explicit confirmation, call `memlabs_replace_lab` with that `planId`
   and `confirm: true`, then poll to its actual final result.

The fixed new topology is:

- Server 2025 DC, 4 GiB startup RAM, enterprise CA on the DC.
- Server 2025 primary site, 12 GiB startup RAM, local SQL Server 2022,
  ConfigMgr **2609**, HTTPS MP and DP.
- Windows 11 **25H2** domain client, 4 GiB startup RAM, ConfigMgr client push.

Preparation pins the exact develop-catalog 2609 media, OS and SQL identities;
it never silently substitutes `current-branch` or another release. Ordinary
single-member deployments do not copy this additional lab media.

Plans are per-account, package/configuration-bound, expire after two hours and
are marked consumed **before** the first graceful shutdown. Execution rechecks
source/media hashes, original secret inventory, every target GUID/storage
dependency and DHCP continuity before teardown. Recognized VM folders are
restricted to the system-drive `MemLabs-VMs` tree and bounded repository
qualification/staging layouts; arbitrary paths cannot be supplied.
Full repository preflight validation uses an explicit read-only projection of
the post-retirement VM inventory in its isolated runspace; live VM metadata and
the real inventory cache are not changed to make the new network appear free.
The normal validators still run. At the destructive lease boundary, destination
absence and prepared source/media/secret inputs are checked again before the
plan is consumed.
Memory projection credits only the current assigned RAM of the exact retiring
VM IDs, never their requested startup/maximum allocations or the preserved DHCP
VM. Name-based rerun credits are not counted twice. The normal 15-percent host
reserve, capped at 8 GiB, is unchanged. Complete native validation is repeated
under the destructive lease before consumption so fresh host-memory pressure
can block teardown.

The approval fingerprint includes disk controller/snapshot attachments, VHD
parent edges, DVD/floppy attachments and preserved infrastructure storage
locations. Cross-target disk/parent ownership and shared external qualification
disks are refused before shutdown rather than relying on deletion ordering.
Preserved DHCP configuration, checkpoint and paging locations cannot overlap
any selected retirement directory.

Shutdown is graceful only. Every target must be independently Off before the
first detach/unregistration; every registration must be absent before private
storage is deleted. The complete old domain is retired, not just its DC. The
existing domain switch is reused and stamped for the new domain; no DHCP
appliance rebuild, restart, global reconciliation or unrelated network cleanup
is requested.

Teardown and new-domain provisioning are separate synchronous, lease-held
stages linked by the same MCP operation. Failures are **not atomic rollback**:
some guests may be Off or deleted, and a failed new lab is retained. A consumed
plan cannot replay teardown. Inspect the exact operation, surviving VMs and
private evidence before administrator-controlled recovery; do not assume that
retrying will recreate old guest contents.
Failures retain a bounded stage/step and target ID; the original cause is
captured before coordinator wrapping and is available only through the usual
private, redacted diagnostic path.

Success additionally requires actual Phase 11 completion, a live active primary
whose WMI build matches the measured signed 2609 setup build, local MP/DP HTTPS
flags and SSL-required IIS paths, the actual bound server certificate and chain,
the running enterprise CA, and the domain client's site assignment,
issued-certificate registration and usable CA-issued client certificate.
`pkiAuthenticationObserved: "NotMeasured"` deliberately does not claim that a
specific live TLS request used PKI rather than an authentication fallback.
The preserved DHCP VM must retain its GUID, power state and uptime.

## Customer-aligned remote-DP staging fixture profile

Select `profile: "DpStaging2509Http"` during preparation for a controlled,
same-site staging experiment. The default remains `StandalonePki2609`; the
presets cannot silently substitute one another.

The HTTP profile pins the catalogued **2509 / 9141 build-family** baseline,
requires signed setup build 9141, and provisions five Server 2025 VMs:

- DC, 4 GiB startup RAM, without a CA.
- Primary with SQL Server 2022 and its normal HTTP MP/local DP, 10 GiB startup
  RAM. Its OS, ConfigMgr and SQL volumes are never pressure targets.
- Three 3-GiB domain-member fixtures: `<prefix>DPF`, `<prefix>DPAUTO`,
  `<prefix>DPG`. Each receives distinct dedicated 2-GiB F: and 8-GiB G:
  SCSI/NTFS data disks. No client push or DP installation occurs during this
  provisioning phase on these remote fixtures.

This 23-GiB profile deliberately postpones **remote** role installation:
automatically installing those DPs before controlling eligible drives would
invalidate the experiment. The ordinary primary DP remains enabled for native
provisioning and package validation. Creation receipts for the fixtures are written privately
inside the deployment lease. Final verification binds their exact new VM
GUIDs, measures non-OS disk/volume identities and available bytes, and saves
`dp-fixtures.json` for subsequent guarded operations.

Provisioning success **is not a reproduced issue**. It reports
`primaryDpInstalled: true`, `remoteDpRolesInstalled: false`,
`diskPressureApplied: false`, and
`reproductionProved: false`. Only after those actual identities are established
may a bounded, receipt-bound experiment allocate filler on a dedicated test
volume. Host, OS, primary/SQL and shared volumes are never fill targets. The
exact F:2-GiB/G:8-GiB exception applies only to the named Server 2025
domain-member fixtures in this control profile; other disks retain the native
10-GiB minimum.
Host attachment checks additionally require exactly the original private
SCSI-backed VHDX data disks and bounded parent graphs, unchanged before/after
guest observation. Windows guests may report those virtual SCSI attachments as
`SCSI` or `SAS`; guest bus text alone is not disposal authority. Exact sizes,
distinct volume/disk identities, NTFS and non-OS/non-boot/non-system checks
remain mandatory.

The agreed core matrix is explicit-F, blank/Automatic initially on F:, and a
healthy-G control on the same primary. Supported DP-creation drive parameters
must be supplied before first installation; the legacy role wrapper's PXE and
default drive behavior is not this experiment's contract. Do not edit generated
drive lists, raw provider properties or SQL to manufacture a result.

### Re-verify an existing fixture lab without rebuilding

Use `memlabs_verify_lab` with the original **replacement operation ID**, not a
preparation plan ID, when final observation failed after native provisioning.
This tool is restricted to privately proven `DpStaging2509Http` creations. It
binds the consumed creation marker, original approved package, unchanged
configuration, historical secret inventory and exact fixture VM receipts.
Expired preparation plans remain usable only as historical read-only evidence;
they never authorize another teardown.

Verification authenticates as `vmbuildadmin@<domain>` and checks the actual
Windows principal, computer identity and joined DNS domain before querying
ConfigMgr. A down-level credential string alone is not proof of domain
authentication. A local token or empty provider result is an unverified
observation, not evidence that the site/media is absent and not a reason to
grant permissions or rebuild. The site must still match its expected build,
primary type, Active status, Normal mode and HTTP MP/local-DP configuration.

Poll the new verification operation. Success returns the measured fixture
disk/volume identities and writes new private verification evidence. The
initial and final observations must retain all five exact VM GUIDs, Running
states and uninterrupted uptime. Failures retain their private original cause
and safe correlation rather than certifying stale observations. The original
failed operation remains unchanged. This operation does not stop VMs,
deploy roles, allocate filler, alter SQL/provider preferences or change
permissions.

The reported `Version=5.00.9141.1000` is a DP property stamp, not independently
verified customer parent-site/binary/hotfix evidence. Record actual installed
site, transfer-component and DP-provider versions. Never connect to the
customer endpoints or export certificate/PFX properties.

`PkgXferMgr`'s exact **"Sent status ... status 4"** message uses internal
`PKG_STATUS_RETRY=4`. Do not report provider summarizer `State=4` as the same
thing; that enum means removal pending. A real reproduction needs the first
correlated `SMS_DP$` temporary write failing with error 112, measured free space,
actual SMB mappings, fresh file bytes/hash and recovery success.

### Run the bounded no-restore staging experiment

The experiment is a separate capability; provisioning or verification does not
install remote roles or apply pressure. Follow the **MemLabs Live Ops workflow**
for these live changes. If the interface does not expose that selectable agent,
apply its documented workflow directly rather than blocking on an unavailable
picker. Confirmed authorization, the coordinator lease, protected code,
independent postconditions and bounded cleanup remain mandatory. Native Windows
elevation is separate: a canceled UAC prompt requires fresh approval before retry.
Every experiment step, status read, inspection, diagnostic read and tracked
cleanup uses the already-running worker without further elevation. Do not
start a separate PowerShell Direct runner or restart the worker to recover from
a client/catalog problem. New privileged operation code needs a separately
approved worker update; reconnecting the adapter alone does not install it.
Do not execute code
from the writable checkout elevated, bypass UAC cancellation, or replay an
uncertain accepted request.

`memlabs_dp_staging_experiment` accepts only `referenceOperationId`, `step` and
`confirm: true`. Confirmation covers the fixed comparison and exact tracked
synthetic cleanup, not arbitrary scripts, paths, credentials or sizes.

1. Re-verify the retained lab. For `step: "Prepare"`, reference the successful
   **verification** operation ID, no more than 30 minutes old.
2. Keep the returned `experimentId`. Reference it for each subsequent step:
   `BaselineA`, `BaselineB`, `BaselineG`, `PressureA`, `RecoveryA`, `PressureB`,
   `RecoveryB`, `PressureG`, `RecoveryG`, then `Cleanup`.
3. Poll every returned operation ID to its actual independently verified result.
   The sequence is deliberate: all three ample-space baselines precede
   sequential pressure/recovery pairs. An already reserved step cannot replay,
   including after an uncertain result or worker restart.
4. On failure, stop and inspect that exact operation's diagnostics. `Cleanup`
   remains separately available with the original `experimentId`, including
   after a partially completed preparation. It never adopts files by prefix.

Use `step: "Inspect"` with the original `experimentId` for a fixed read-only
inspection, including after cleanup. It measures the allowlisted role fields
(preserving missing-field details), actual share/log/binary discovery, selected
Windows-feature/service states and bounded, redacted primary setup-log excerpts
for only the three known fixtures. It does not install, repair, refresh or
remove roles and cannot satisfy a mutation-step prerequisite.

`PrepareOwned` starts a **new** setup generation from an incompletely prepared
parent only after its tracked cleanup independently succeeded and before that
parent created any payload, package or filler. Existing roles require their
exact private accepted creation intents; they are refreshed through supported
APIs, never recreated or adopted by name. Unknown roles, uncertain submissions,
graph changes and previous pressure campaigns are rejected.
Ownership can span at most eight privately bound incomplete setup generations.
Every ancestor must have verified cleanup and the same original lab/graph;
cycles, duplicate role intents and any prior payload/package/filler stop recovery.

Preparation verifies the exact site-server computer SID/token evidence and its
single source address on the original lab subnet. It first measures the actual
preferred IPv4 address on each retained primary/fixture's authenticated-domain
adapter. Using the exact privately bound DC and approved native DNS helper, it
reconciles only those four host A-record sets in the private AD-integrated zone,
records before/after outcomes, and clears the four guest resolver caches.
Planned or stale DNS addresses are not accepted as guest identity; ambiguous
addresses, changed VM/storage bindings, foreign names or a different subnet
stop the repair. DHCP, guest NIC addressing and unrelated DNS names are not
modified.
On only the three bound
fixtures it installs missing supported DP Windows features, enables only the
fixed WMI/SMB inbound domain rules (newly enabled rules restricted to the primary
source address). It also supplies the normal SiteSystem remote-management
baseline with fixed inbound TCP 80/135/445/1024-65535 and UDP 135 rules across
profiles, restricted to `LocalSubnet`, rather than disabling the firewall.
Conflicting rule identities are rejected; effective rules and profile states
are measured. It sets Remote Registry to Automatic/Running and supplies the verified site-server
computer administrator prerequisite only when absent. It does not disable
firewall profiles, change local-account token filtering, grant arbitrary
principals or restart VMs.
The exact verified computer SID is passed to the native local-group cmdlet as
its canonical SID string. Only the fixed Windows-prerequisite action receives
a bounded 20-minute guest-command budget for servicing; ordinary observations
and role calls retain 120 seconds, and the coordinator lease covers the entire
operation and independent postcondition.
Before each role creation/refresh, preparation reuses the native
`Invoke-Phase11LocalSystemProbe` helper from its hash-verified approved source
snapshot. The temporary, bounded SYSTEM task runs on the primary and must
resolve the exact fixture, connect to RPC/SMB, and read its actual domain/name
through DCOM/WMI without alternate credentials. Task/workspace cleanup is
mandatory. This verifies the site-computer network path, not host-to-VM
PowerShell Direct or rule presence; failure stops before the DP command.
Read-only inspection also returns the effective fixture firewall profiles,
selected rules/ports/address filters, network profiles and preferred addresses.
Owned-role refresh submits only a run-tagged description through supported
`Set-CMDistributionPoint`; it does not set drive preferences or the 1024-MiB
reserve. Preparation verifies the complete fixed parameter sets for role
creation, refresh, package creation, distribution and removal before guest
writes. Generated drive lists still require independent provider/registry
readback; a submitted refresh is not proof of rediscovery.
Preparation certifies installed roles and removes only owned G exclusions.
The first real baseline may complete supported drive discovery; its successful
result still requires G in both provider and registry candidate lists.
Final report validation preserves that same exception only for the baseline's
initial candidate lists: G must already be healthy and unexcluded, and must be
listed when the baseline succeeds. It does not retroactively require completed
discovery before the discovery baseline itself.
Offline re-evaluation of retained measurements must be labeled separately from
the original worker verdict; it never rewrites completed operation history.
Every pressure, recovery and cleanup-verification transfer requires that proof
before submission. Baselines keep the actual 512-MiB payload and 1024-MiB
reserve: native content is preserved, staging must physically fit the file,
and ConfigMgr's real terminal outcome decides success rather than an extra
fixed 1.5-GiB staging-space assumption. Preparation reports
`gEligibilityVerified` explicitly and never claims a completed reproduction.
Artifact-only cleanup after failed preparation reports measured volume
headroom without deleting native content to reach an arbitrary free-space
floor. A completed pressure campaign still requires the separate three fresh,
successful cleanup-verification transfers.

`MarkerPlacement` is a separate, one-shot follow-up referencing a successfully
cleaned original campaign. It keeps the installed A/B roles, F: staging shares,
1024-MiB reserve and healthy eligible G: unchanged. It compares marker absent
and run-owned `F:\NO_SMS_ON_DRIVE.SMS` present using different real 512-MiB
payloads, with bounded real F: filler targeting 768 MiB free in both trials.
This fits the incoming staging file while keeping F: pressured; it is not the
original 192-MiB incoming-write-failure test. Fresh recovery follows each pair.
Only ledger-owned filler, markers, sources and packages are removed, including
on failure; preexisting markers are never adopted or deleted. The follow-up
uses a new private child ledger and never replays the original campaign.
Report the incoming staging path and final physical FileLib path separately;
an installed F: outcome must not be relabeled as an expected G: result.
The opt-in placement classifier distinguishes the exact sender's incoming
temporary-write 112 from a same-attempt AddFile boundary followed by
`0x80070070`. The latter proves an import-phase disk-full return, not an F:
FileLib copy by itself; that attribution additionally needs correlated
provider destination-path/error evidence. Raw bounded provider logs remain
retained for that distinction.

The DP provider binary is `smsdp.dll`; its log is `smsdpprov.log`. Discovery
keeps those distinct rather than waiting for a nonexistent `smsdpprov.dll`.
The DP provider log is collected where present, but its creation is not a
product installation-success contract. Before pressure, a real fresh baseline
transfer must still prove provider/version/content success. Stable installed
native DP products are recorded privately and preserved; later package-set or
version changes stop the experiment rather than deleting unrelated content.
The inventory uses a keyed polymorphic WQL query against
`SMS_PackageBaseclass`, so boot images and other native package types are not
mistaken for missing legacy `SMS_Package` objects or an empty abstract-class
enumeration. Read-only inspection returns the same bounded native inventory.
Native package identity/current version is independently checked in the local
public `v_Package` SQL view and must agree with the exact installed per-DP
summary. Missing provider visibility is reported, not equated with absence;
missing/ambiguous SQL metadata or disagreeing versions remain failures.
Synthetic test packages still require their own positive provider
SourceVersion/StoredPkgVersion, exact target status and physical FileLib proof.

Preparation rechecks historical inputs, exact creation receipts for all three
fixtures, freshly protected verification of all five lab VM GUIDs, current
private host/checkpoint/parent graphs, actual domain identity,
independent WMI/SQL site identity and the installed supported cmdlet contract.
It preserves preexisting C: exclusion markers, refuses conflicting F:/G:
markers, and controls initial G: eligibility before installing the A/B roles.
Case A explicitly requests F; B omits all four drive arguments; G explicitly
requests G. All use HTTP, intranet, a UTC certificate expiry and the unchanged
1024-MiB minimum-free-space reserve, without pull, prestage or PXE.

After initial F/F/G `SMS_DP$` mapping is measured, only run-owned G: exclusions
are removed. G must then be present in **both** provider candidate lists and
the corresponding actual DP registry lists, with adequate measured capacity.
If supported discovery has not established that state, preparation stops;
generated lists, raw preferences, SQL and staging shares are never edited.

Every baseline, pressure, control and recovery uses different real bytes and
a different SHA256 for a **536,870,912-byte** file. Native allocated-byte,
attribute, deduplication, volume and file-identity checks reject logical-only
or reused content. Installed success requires a positive matching package
`SourceVersion`/`StoredPkgVersion`, one exact assignment row, installed
summarizer State 0 at that version, detail MessageState 1, and an independent
hash of the actual FileLib bytes. Optional target-version fields, when actually
exposed, must also agree. Assignment-class version fields are not invented.
A queue submission, null state or zero matching rows is never success.

Preflight checks actual provider class metadata rather than assuming that a
documentation page and indexed product source have identical layouts. The
supported detail profiles are `Name`/`NalPath`/`LastUpdateDate` and
`DPName`/`MessageTime`; types and exact package/site/verified fixture identity
must agree. Missing or conflicting profiles stop before role preparation.

Filler is restricted to each exact new dedicated F: volume, at most **2 GiB
aggregate per fixture**, targeting 128-256 MiB initial free space. G, OS, host,
primary/SQL, DC, DHCP and shared storage are never filler targets. Host backing
volumes require 16 GiB free and the host requires 2 GiB available memory before
new allocations. Cleanup still measures headroom but may reclaim tracked
artifacts when allocation headroom is low.

The worker holds the host-wide lease synchronously through observations,
mutation, independent postconditions and failure evidence. It retains immutable
per-artifact intents before writes, original causes, exact operation IDs,
bounded component-log captures, versions, mappings and free-byte measurements.
Rotated/truncated logs or exhausted evidence bounds stop the trial rather than
manufacture a first-failure conclusion. An earlier unrelated or FileLib-stage
error is not relabeled as an incoming staging write returning Win32 112.
The source-backed classifier parses server, CMTrace and standalone DP envelopes,
normalizes Windows minute-bias timestamps correctly, and requires a newly
observed primary sender job/package/version/target boundary. Only an exact
`Cannot write to ...\SMS_DP$\... .temp, Win32 error = 112` path with the fresh
file hash can identify the target failure. Numeric content IDs, retry status 4,
missing thread/provenance and DP import-stage errors cannot manufacture it.
This is the earliest observed failure within that new sender attempt, not an
unsupported global causal ordering of all machines.

Ledger records are flushed privately and atomically published without replacing
existing records. The outer worker, after validating completion streams,
finalizes authoritative terminal results; a durable failure takes precedence.
An interrupted provisional result cannot authorize a successor. Cleanup
distinguishes positively proven non-submission from uncertain accepted package
removal and never blindly resubmits the latter.
Terminal records/readback share a **192-KiB** UTF-8 budget, leaving room for the
unchanged **256-KiB** control frame. Complete twelve-run reports are round-trip
tested; an oversized outcome explicitly fails while retaining measured recovery
identity, postcondition flags, journal correlation and the private original cause.

This strategy takes or restores **no checkpoints**. Cleanup cancels/removes only
ledger-owned synthetic packages, releases exact filler/source files and owned
markers, and refuses unknown files or reparse points. It never deletes
ConfigMgr product trees or removes the primary DP. When preparation completed,
cleanup additionally requires fresh successful recovery distributions to all
three fixtures before final synthetic cleanup. Newly installed fixture roles
remain for inspection. Partial preparation cleanup reports recovery as
unverified rather than claiming that the matrix ran.
Fresh cleanup-verification phases and exact NTFS directory-retirement identities
are retained separately, so a partially retired root does not require replaying
transfers or adopting a directory by name. Final cleanup returns an immutable
per-case `Reproduced`, `NotReproduced` or `Inconclusive` evidence report.

## Diagnose failures without elevation

Call `memlabs_get_diagnostics` with the exact operation ID. It can read this
account's retained deployment diagnostics and new deletion results even after
the worker restarts. It never accepts a caller-selected file, runs a guest
probe, installs software, repairs state or reads another account's jobs.

Results contain a safe summary, typed outcome flags when available, phase,
recent structured warning/error records, read limits and omission notices:

- At most the newest two structured deployment logs, 64 KiB from each.
- Initialization uses the exact `VMBuild.jsonl` name before a domain logger
  exists; it is included alongside the bounded `VMBuild.<name>.jsonl` logs.
  Headless automation never requires a console window-title setter.
- At most 20 returned events; each message is at most 480 UTF-16 code units,
  including its truncation marker, without splitting a surrogate pair.
- Shared redaction helpers are loaded only from their hash-verified approved
  snapshot. Known sealed/historical secrets are redacted; sensitive/config
  messages and URLs are withheld or sanitized.
- Leading partial records and incomplete final lines are discarded before
  returning text. Truncation and withholding are explicit.
- A single standard UTF-8 BOM is accepted only at the beginning of a complete
  file, matching Common's logger. Embedded/duplicated BOMs and genuinely
  malformed records remain explicit failures with raw contents withheld.
- Historical guest credentials and storage-token material must be usable.
  A protected per-job `redaction-inputs.json` inventory, sealed before
  provisioning starts, binds every original credential/configuration filename,
  length and SHA-256. Missing, added or changed inputs invalidate the proof;
  one remaining valid configuration cannot hide a missing historical file.
  Missing, empty or unusable historical material withholds private summaries,
  notices and log messages rather than falling back to rotated current secrets.
  Deletion diagnostics use the original creation job's historical material.
  Typed physical-outcome flags remain available when free text is withheld.
  Encoded signature fragments
  are redacted across URI percent-escape hex spellings.
  Malformed complete log records
  report an error without exposing raw contents.
- Raw logs, transcripts, credentials and private configuration are not returned.

The last 32 completed operations are kept in worker memory for
`memlabs_get_operation`. After worker exit, old deployment diagnostics may
report `RetainedDiagnostics`: that is historical evidence, **not** a new claim
of current VM health or a verified final operation result. New deletion jobs
retain their private correlated result.
If only a deletion request survived, diagnostics explicitly reports the missing
final result without claiming success or failure of the physical deletion.
Older deployment jobs without the sealed input inventory deliberately report
`redactionState: UnprovenInventory` and withhold free text. Their safe phase and
typed metadata remain available. The tool never reconstructs an authoritative
historical inventory from whichever files happen to remain.
A saved failure phase of zero is not proof that provisioning never advanced:
the failure writer may have reset that field. Use retained events when their
redaction proof is available.

Startup failure before the worker is available uses **Retry / Diagnostics /
Back** in the UI or:

```powershell
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Diagnostics
```

Do not automatically retry canceled UAC or replay a mutation whose response
was lost. Query status, its exact operation and diagnostics first. Never remove
a host lease, kill its owner or bypass active deployment coordination.

## Updates, evidence and current limits

Client-only changes need only an unelevated MCP adapter reconnect. Continue
using the existing worker for its already-approved operations; ordinary Start
also reuses it without inspecting changed checkout/media bytes.

Only when deliberately installing changed privileged operation code, wait for
the active operation to finish, explicitly Stop and Start control to approve
the new snapshot, then reconnect the MCP adapter. This is administrator
maintenance, not part of running or retrying a repro. Existing workers never
load changed writable checkout code, and clients never install updates or
elevate themselves.

Private control records and ownership receipts live under
`%ProgramData%\MemLabs-CopilotControl\<user-SID>`. New deletion results use
`Operations\<operation-ID>`. Deployment evidence uses
`Deployments\<operation-ID>`. Protected packages are installed under
`%ProgramFiles%\MemLabs\CopilotControl\Packages`.

The host coordination journal is
`%ProgramData%\MemLabs\LiveOps\operations.jsonl`. It is diagnostic evidence,
not ownership authority; shared coordination participants may write it.
Private receipts and protected code, not that journal or mutable VM notes,
authorize guarded operations.

Not exposed: arbitrary host PowerShell, forced power-off, standalone domain/DC removal,
arbitrary rebuild/restore, arbitrary roles/OS profiles, automatic directory-service
cleanup or automatic private-workspace/media cleanup. Add future capabilities
as separate fixed operations with explicit authorization and focused tests.
Whole-domain retirement exists only inside the explicit prepared replacement
workflow above.

Regression checks do not change live VMs:

```powershell
pwsh -NoProfile -File .\vmbuild\tools\Test-CopilotControl.ps1
pwsh -NoProfile -File .\vmbuild\tools\Test-CopilotControlLifecycle.ps1
pwsh -NoProfile -File .\vmbuild\tools\Test-CopilotControlLab.ps1
pwsh -NoProfile -File .\vmbuild\tools\Test-CopilotControlDpRepro.ps1
pwsh -NoProfile -File .\vmbuild\tools\Test-DpReproGuestContracts.ps1
powershell -NoProfile -File .\vmbuild\tools\Test-DpReproGuestContracts.ps1
```
