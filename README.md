# memlabs

ARM Template and DSC configurations for deploying an Azure VM with Hyper-V, and for deploying ConfigMgr lab virtual machines on this Hyper-V host.

## Diagnostic configuration exports

[`New-Lab.ps1`](vmbuild/New-Lab.ps1) writes a redacted
`VMBuild.<domain>.config.json` beside the deployment log. Activation keys
(`productID`, `SysCenterId`, and product/license key fields), passwords,
credentials, secrets, and token fields are omitted recursively. Credential
objects and credential-bearing diagnostic text/URLs are redacted. Inline
sidecar-write fallbacks and configuration error context use the same protection;
failed redaction omits the configuration and reports a warning, never raw JSON.

Shared MemLabs logging also redacts the actual password loaded from
`cache\vmbuildadmin.txt`, including escaped representations in native errors,
console/notification output, CMTrace/JSONL buffers, progress diagnostics, crash
reports, and configuration diagnostics. This is value-based protection, not
just matching fields named `password`. The mRemoteNG 32-bit encryption fallback
passes credentials through redirected input, never generated script text or
process arguments. Restart the launcher after updating to load these changes.

`Write-Exception` writes the complete redacted root message, exception type,
HRESULT, error identity/category, and crash-report path directly to CMTrace and
JSONL logs, including calls without additional diagnostic data. Native exception
messages and custom `ErrorDetails` are logged separately. Offline investigation
no longer depends on potentially truncated call-stack arguments.
Console and crash-report output remain available.

Modern self-contained x64 mRemoteNG builds require x64 PowerShell 7 with a
.NET runtime matching or exceeding the package's target framework (currently
`.NET 10`). The primary loader selects the modern BouncyCastle dependency and
resolves the provider from the installed assembly. Primary failures report the
original sanitized error and host/runtime context; only legacy .NET Framework
builds may retry in 32-bit Windows PowerShell. An encryption failure leaves the
existing connection file and credentials unchanged, including overwrite requests.

Runtime settings, activation, and guest deployment configurations are unchanged.
This only protects newly generated MemLabs diagnostics; existing logs,
archives, and OneDrive copies are not cleaned. Review other collected files
before sharing. Validate with
[`Test-ConfigDiagnosticRedaction.ps1`](vmbuild/tools/Test-ConfigDiagnosticRedaction.ps1)
and [`Test-LogSecretRedaction.ps1`](vmbuild/tools/Test-LogSecretRedaction.ps1).
[`Test-MRemoteNGEncryption.ps1`](vmbuild/tools/Test-MRemoteNGEncryption.ps1)
also verifies the primary path against an installed modern mRemoteNG package.

## Phase 11 interrupted certificate validation

If a PKI probe loses PowerShell Direct or times out, Phase 11 keeps the original
validation failure and saves `<VM>-Phase11-<timestamp>-VmInterruption.json`
beside the build log. It records fresh host VM state and target-scoped Hyper-V
lifecycle events matched by its resolved VM ID, never by a reused friendly name.
An unresolved/ambiguous VM produces explicit capture errors instead. A guest
already observed as running also gets one bounded,
non-rebooting evidence request for boot time, reboot flags, relevant services,
process IDs/start times, and shutdown/application/PowerShell/WMI event metadata.
Unavailable guests and partial or truncated captures remain explicit.

The capture does not start/restart a VM, change certificates, or retry validation.
It omits command lines, script-block text, full event messages/XML, and unrelated
VM events; the saved document uses the shared diagnostic redactor. PowerShell
events retain metadata only. A `Stopping` observation or broken socket does not
by itself identify the shutdown initiator or prove a certificate defect.

## Reporting diagnostics

For missing ConfigMgr reports or a blank report portal, run
[`Get-ReportingDiagnostics.ps1`](vmbuild/tools/Get-ReportingDiagnostics.ps1)
from elevated PowerShell on the MemLabs Hyper-V host:

```powershell
pwsh -NoProfile -File .\vmbuild\tools\Get-ReportingDiagnostics.ps1 -VMName PKIPS1SQL -SiteCode PS1
```

The fresh process avoids reusing functions loaded before a `git pull`. Host
PowerShell 5.1/7 uses cached MemLabs credentials; no manual guest script copy is
required. The collector is **file-first**, rather than one large guest pipeline:

1. **Before guest PowerShell:** copy raw reporting/setup/site logs through SMB
   admin shares, using current Hyper-V IPs plus name/address alternatives. The
   reporting VM and its owning site server are captured independently. Known
   C: and data-drive locations and log directories inferred from service paths include
   PBIRS/SSRS, SRSRP, ConfigMgr, SQL ERRORLOGs, and selected live event-log files.
   Relevant WER `Report.wer` crash descriptions are copied, never memory dumps.
2. **Independent host reads:** authenticated native WMI/DCOM and event RPC,
   host SOAP/HTTP/REST, and read-only SQL catalog queries run in bounded workers.
   Portal script responses are retained as non-executable text (2 MiB per asset)
   and HTTP error pages retain status/body excerpts for blank-page analysis.
   SQL tries a known local-VM IP with the configured instance/port when host DNS
   fails. HTTP credentials never follow a cross-origin redirect.
3. **Isolated missing-data fallbacks:** individual guest probes use PowerShell
   Direct, then existing WinRM. A broken Direct channel opens a per-VM circuit
   breaker instead of being retried for every remaining probe. Host evidence is
   retained even if both guest PowerShell methods fail. Fresh crash/resource/
   Defender events are then requested through native event RPC.

Raw files, manifests, and `*-Reporting-<id>.partial.json` checkpoints are saved
flat beside the build log, so normal synchronization captures them **while the
collection is still running**. Each stage atomically updates the host checkpoint.
Completed and aborted-copy bytes survive worker timeouts; aborted snapshots are
explicitly incomplete. Text logs up to 32 MiB are copied in full, larger logs
retain their last 8 MiB, and each copy pass has a 256 MiB budget. Live EVTX files
must fit 64 MiB and are never tailed or represented as filtered/verified events.
Their native event-RPC counterpart is collected separately. `Security.evtx`,
raw RS encrypted configuration/DSNs, and credential caches are not exported.

The latest usable JSON defaults to `logs\<VM>-ReportingDiagnostics.json`.
Critical unavailable facts create a separate `*.failure-<id>.json` without
overwriting earlier successful output. `-OutputPath` overrides this location.
`-AsJson` returns one document but still retains raw files and checkpoints.
`CollectionStatus`, `CollectionFailed`, `Attempts`, `FileManifests`, and
`CollectionErrors` distinguish measured zero reports from unreadable data and
show which source supplied a recovered fact. Source SHA-256 fingerprints are
retained for the entry point, host helpers, transport, and bounded-worker code.
Guest attempts include the probe name, target, and successful fallback, not just
errors. Failed web/catalog routes remain in `Attempts`, with `Recovered` and
`RecoveryEvidence` identifying verified alternative measurements. Those recovered
transport failures alone do not mark a complete capture as partial. Missing facts,
incomplete file capture, and other unrecovered probe failures remain explicit;
Phase 11 reports recovered transport failures separately from capture gaps.

The collector does not install software, launch a browser, mount/modify a live
VHDX, restart the VM/services, or change firewall, DNS, trust, credentials, or
database configuration. Existing network access and administrative permissions
are required: if every independent transport is blocked, the manifest records
that limitation rather than inventing an empty healthy inventory. Local
Windows PowerShell 5.1 collection remains available by omitting `-VMName`.

Phase 11 automatically retains a snapshot for **every** reporting-point validation,
including otherwise healthy checks so browser-only blank pages still have evidence.
Files are saved beside the domain build log as
`<VM>-Phase11-<timestamp>-ReportingDiagnostics.json`; their paths appear in the
validation output. Collection precedes reporting health/role probes that can warm
or restart the reporting service. The owning site's `srsrp.log`, `srsrpsetup.log`, and
`sitecomp.log` are also collected. SQL-hosted reporting points resolve their owning
site even when the SQL VM has no `siteCode`.

Validation requires published ConfigMgr reports in the expected site folder,
verified through SOAP or an explicitly successful, site-scoped SQL catalog read,
and a responding portal with its required JavaScript assets and catalog API.
Older integrated SSRS instances without the v2 API retain SOAP/portal validation.
Collection or verification failures remain visible failures, not successful empty
report inventories. Portal assets also record class static initialization blocks:
an installed Edge older than Chromium 94 fails validation when that syntax is
present, even if the portal and API return HTTP 200. An unavailable browser
version is explicitly unverified, not assumed compatible. These checks do not
claim to execute the browser UI or establish a universal supported-browser floor.

### Protected Windows Widgets settings

Windows can deny writes to the optional `AllowNewsAndInterests` Widgets policy.
Guest provisioning and base-image customization report this as **Blocked by
Windows** and continue without changing registry ownership or permissions.
On branches with shared Phase 10 Windows customization, the result also retains
the setting in `Blocked`; other machine-setting failures still fail maintenance.
This does not claim that Widgets was disabled when Windows rejected the write.
Run `vmbuild\tools\Test-WidgetsPolicy.ps1` for isolated regression checks.

### Browser maintenance and empty catalogs

Early provisioning still suppresses Edge Update to avoid extra pending-file
renames and reboots. Phase 10
[`Fix-EdgeServicing.ps1`](vmbuild/Fixes/Fix-EdgeServicing.ps1) installs the current
official Stable release, verifies its installed version, and restores Edge
updater services/tasks. The internet-connected host resolves and caches the
Microsoft-signed MSI, then injects it into guests that need an upgrade; guests
verify the local package without contacting internet endpoints. Isolated guests
are supported, but a fully disconnected host still needs access to the official
metadata/download endpoints. It also runs through maintenance for existing Windows
VMs; offline root CAs, proxy, Linux, OSD, and AAD-client roles are excluded.
It does not downgrade a newer browser, override managed update policies, restart
the VM, or forcibly close browser windows. Reopen existing Edge windows afterward.
Download, policy, installation, or updater-restoration failures remain explicit
maintenance failures. Microsoft requires a
[current supported browser for Power BI Report Server](https://learn.microsoft.com/en-us/power-bi/report-server/browser-support).

A blank browser and an empty catalog are separate checks. If the ConfigMgr
Reporting Services Point was removed or its ReportServer database recreated,
re-add/reconfigure that role against the intended database and confirm publication
in `srsrp.log` and the `ConfigMgr_<site>` folder. Updating the browser cannot restore
reports to a newly empty database; do not repeatedly recreate it to fix a blank UI.

Validate without a lab using
[`Test-ReportingDiagnostics.ps1`](vmbuild/tools/Test-ReportingDiagnostics.ps1)
and [`Test-ReportingValidation.ps1`](vmbuild/tools/Test-ReportingValidation.ps1).
[`Test-EdgeServicing.ps1`](vmbuild/tools/Test-EdgeServicing.ps1) uses mocked
installers/services/tasks and does not change host software or update settings.
[`Test-ReportingProbeBounds.ps1`](vmbuild/tools/Test-ReportingProbeBounds.ps1)
also exercises real HTTP response stalls and the shared transport timeout in
the Windows PowerShell 5.1 guest runtime.
It also runs isolated guest probes through real local Windows PowerShell
remoting, without nested PowerShell workers in the guest.
[`Test-VmCommandFailureDetails.ps1`](vmbuild/tools/Test-VmCommandFailureDetails.ps1)
covers the shared command wrapper's failure envelopes.
[`Test-ReportingResilience.ps1`](vmbuild/tools/Test-ReportingResilience.ps1)
fault-tests copy ordering, locked files, exact byte limits, DNS/SMB/RPC/Direct/
WinRM failures, SQL recovery, and durable partial output.
[`Test-ReportingNativeWorkers.ps1`](vmbuild/tools/Test-ReportingNativeWorkers.ps1)
executes real host workers, valid SOAP catalogs at zero/one/multiple-report
boundaries, raw file/configuration capture, and interrupted-copy retention.

## GenConfig: deploying and updating VMs

An empty VM list is allowed while browsing, editing, or saving a draft. Choosing
**[D] Deploy / Apply Changes And Save Config** with nothing queued reports
**Nothing to deploy or update**, rather than an unnamed-VM error. Actual unnamed
VM entries still fail validation.

To update only existing VMs, select them under **Existing Virtual Machines**,
change the supported properties, and use the same **[D]** action. Modified VMs
are staged as existing-VM updates; no new VM is required. Unchanged inventory
and reverted edits do not count as queued work. The same action also handles
new VMs and existing-VM updates together.

Updating a deployed VM does not download its OS base VHDX again, even when its
configuration uses a moving image alias such as Windows 11 latest. New VMs still
acquire their base images; SQL/ConfigMgr media checks remain enabled for reruns.
`-DownloadFilesOnly`, `-DownloadAll` on `Get-FilesForConfiguration`, and
`-ForceDownloadFiles` still explicitly acquire the requested images.

When every staged existing-VM change is limited to RAM or dynamic-memory
settings, **Deploy / Apply Changes** applies the Hyper-V host changes directly
and returns to the domain edit menu without running deployment phases. Results
stay visible until you press Enter, including failures queued for retry. The VM
restarts only when its memory settings actually change; its VM notes and pending
edit markers update only after Hyper-V succeeds. Mixed changes still use the full
deployment path. Post-deployment memory restoration now also honors static
memory (`DynamicMinRam = Memory`) instead of re-enabling dynamic memory.
The deployed-VM list rounds displayed RAM to at most two decimal places.
Smart inventory refreshes read startup and assigned RAM from the current Hyper-V
objects, including changes made outside MemLabs, without remeasuring disks.
RAM quick-apply marks that inventory dirty, so its next smart refresh also runs
while the edit menu normally suppresses background refreshes. Ordinary refreshes
retain their three-second throttle; this does not add a Hyper-V event watcher.

When expanding an existing lab, hidden dependency VMs are reference context, not
permission to replay their configuration. They do not receive ordinary DSC,
automatic maintenance, validation/recovery jobs, memory restoration, or startup
setting changes. Requested VMs compile their own phase configuration rather
than clearing or replacing the existing DC's DSC state. Deployment logs identify
the requested action and why an existing prerequisite is observed.

Existing prerequisites use **stop and report**, not automatic repair. An
unrelated broken/stopped SQL server does not block adding a client. A required
DC that is stopped or cannot serve AD/DNS does block domain-dependent work,
without starting it, restarting it, or repairing its services.

The existing Primary's client-push action only submits the explicitly requested,
uniquely discovered resource IDs. It does not configure push accounts, disable
automatic push, trigger discovery, force reinstallation, or run the Primary's
setup/content workflow. Missing discovery or an unavailable existing provider
is a specific blocker; successful submission is not proof of client installation.
Phase 11 still validates the requested client.

Existing-site BitLocker enrollment, OSD targeting, and role additions use
separate owner-site action jobs, concurrent with the requested new VM's setup.
They do not launch the Primary's DSC or general workflow. BitLocker enrolls only
requested clients into the existing policy; OSD uses private target-only objects
instead of rewriting existing sequences/deployments; role actions configure
only the requested role and its minimum new account bindings. Missing required
existing infrastructure is a specific blocker, not permission to repair it.
If no Primary is dependency-only context, BitLocker stays with the requested
site's ordinary Phase 8 workflow. Fresh multi-Primary builds do not need an
existing-site BitLocker owner.

Requested role workers wait on a current-run receipt written to their own
staging folder, not the existing Primary's old workflow receipt. Failed scoped
actions publish their specific blocker without replaying the hierarchy.
Role preparation and barriers also apply when site installation is disabled,
including ordinary SiteSystem, WSUS and remote-SQL targets. A target-only worker
retry preserves the outstanding action identity and never restarts its owner.
Ordinary coordinator-based retries retain their original preparation generation
and coordinator cohort; missing recovery identity stops instead of replaying
the hierarchy. Malformed scoped metadata fails before barrier declaration.
Explicit existing-VM edits and ConfigMgr-option changes remain requested work,
rather than dependency-only context.

Adding a child Primary uses the retained CAS's native installation/source,
provider and CAS-local update state, then observes only the new child link.
The CAS's old install/SUM receipts and unrelated replication links are not
recovery targets. A requested child SUP checks only the CAS's selected WCM
upstream endpoint; a child without a requested SUP skips that dependency.
If needed, WSUS administration API tools are provisioned only on the requested
child, not the retained CAS. Existing SQL dependencies keep their service,
trust and MAXDOP state; only a proven new requested site's account binding may
be added.

After domain join, only new requested machines receive necessary existing
ConfigMgr group membership and System Management delegation. An existing
hierarchy's missing/conflicting group, container or deny policy stops the run;
DC DSC, templates and old memberships are not reconciled. Introducing the first
site can provision its new directory objects, rather than repair an old site.
New delegation is verified as unrestricted object/descendant access, not a
matching SID with an object-restricted ACE.
Proxy ACLs and relay changes are scoped to requested VM/path identities, even
in post-phase hooks. External schema media is observed, not remounted or
re-shared merely because host inventory resolved its VM.

Inherited enabled OSD application steps require exact application/DT/content
revision mapping and reported Installed content on each selected DP before
target import or PXE advertisement. Disabled ancestor groups are excluded,
dynamic unresolved application lists stop explicitly, and old application
content is never redistributed to make the operation pass.
Contentless deployment types are verified against their exact definition
identity/revision, so a content-bearing sibling does not invalidate them.

Remote SMS Provider installation is a product-safety exception: its native
setup also performs broader existing-site maintenance. A missing/broken
provider therefore stops with that explanation instead of running setup.
A healthy exact-target provider can be verified without reinstalling it.
Passive expansion never removes an existing active-site DP automatically.
Any required content-library relocation is an explicit site-wide prerequisite,
not a general repair: its destination must be reserved and empty, package
processing can pause, and native cutover/prerequisite checks must complete
before adding the Passive role. Populated unrelated destinations are rejected.

Validate with `vmbuild\tools\Test-DeploymentIntentIsolation.ps1`; use
`-GuestOnly` under Windows PowerShell 5.1 for the guest action/owned-workflow
contracts and read-only dependency probes.
The isolated runtime, scoped role receipts, BitLocker, OSD, and role actors have
focused `Test-ExistingHierarchy*` / `Test-ScopedHierarchyActionReceipts.ps1`
regressions under `vmbuild\tools`. The retained-CAS and exact SQL authorization
checks are `Test-RetainedCasNativeDependencies.ps1` and
`Test-ExistingSqlAuthorization.ps1`.

VM inventory and disk-size caches are published atomically, so Ctrl+C during a
cache write leaves the previous complete cache intact. Unreadable or incomplete
inventory is discarded and rebuilt rather than reused as zero resource totals.

Cleared, single-entry, and array message collections support multiple validation
failures without runtime exceptions. This does not change which configurations
pass validation or the existing warning/error override switches.

Validate without deploying a lab:
`.\vmbuild\tools\Test-GenConfigInvalidReferences.ps1`.

### ConfigMgr 2609 media revisions (develop)

The develop catalog offers **2609-SR2 (current, default)** and
**2609-SR1 (withdrawn; fallback only)** in the ConfigMgr version menu.
Existing configurations using `2609` select SR2. Set `cmOptions.version`
to `2609-SR1` or `2609-SR2` to select a specific revision; `current-branch`
defaults to SR2. Restart the launcher after updating so the revision-aware
host and guest scripts are loaded.

SR1 retains its original Azure blob and MD5. SR2 uses a separate ISO, so
cached SR1 media is not overwritten or mistaken for SR2. Both are 2609
baselines, including with Offline SCP; selecting a revision does not request
an in-console update named `2609-SR1` or `2609-SR2`. Production's filelist
is unchanged.

## GenConfig: network editing

For an OSDClient on a custom subnet, add a SiteSystem with `installDP` enabled,
open its **network** row, and select the OSDClient's subnet. Site systems can
use a different subnet from their site server. The missing-local-DP warning
clears once a DP shares the OSDClient's subnet. Remote DP subnets are included
in AD subnet and boundary-group generation even when client push is disabled.

New site systems still start on their site's subnet; passive site servers
retain their site-associated subnet rule. Cancelling a subnet selection or
receiving no replacement subnet leaves the configuration unchanged and
returns to the property menu instead of failing on a null `CurrentValue`.
Validate the menu and custom-subnet OSD behavior with
[`Test-GenConfigNetworkEdits.ps1`](vmbuild/tools/Test-GenConfigNetworkEdits.ps1).

## GenConfig: switching back to local SQL

For a new build, select the Primary or CAS, open **Select SQL**, and choose
**Local SQL**. This restores local SQL settings and removes the previous remote
SQL VM (both nodes for SQL Always On). If that VM was already deleted, GenConfig
clears the stale reference and reports the recovery instead of stopping.
The server's SUP database reference follows SQL back locally when it pointed to
the removed VM; an explicit WID or unrelated WSUS SQL selection is preserved.
Enabling a SUP while its site SQL VM is missing uses WID rather than an empty
database-server name. These are configuration changes for a new build, not a
database migration on an already deployed site.

GenConfig reports missing or ambiguous VM references, empty VM names, missing
site dependencies, and incomplete SQL Always On partners as **validation
failures**, not parameter-binding crashes. Edits rejected for missing dependencies
preserve the previous settings, and their errors remain visible through the next main-menu redraw.
Validation failures block dependency enhancement; a validation exception cannot
be treated as success merely because warnings are allowed. Unexpected
implementation errors outside that validation boundary are not silently hidden.
The main-menu action boundary also catches argument-binding errors from nested
edit paths, logs their details, and returns to a validation banner instead of
terminating GenConfig. This is a narrow safety net, not a blanket exception catch.

Run the isolated regression checks without deploying a lab:

```powershell
.\vmbuild\tools\Test-GenConfigInvalidReferences.ps1
.\vmbuild\tools\Test-GenConfigSqlTransitions.ps1
.\vmbuild\tools\Test-GenConfigWsusMemoryDefaults.ps1
```

## GenConfig: removing an Offline Root CA

Removing an Offline Root CA VM from the configuration while `UseOfflineRoot` is
enabled asks whether to disable Offline Root and remove the VM. Choose **Yes** to
disable `UseOfflineRoot`, clear `OfflineRootCAVM`, and remove the VM so it is not
recreated on the next menu refresh. PKI infrastructure, the Issuing CA selection,
and ConfigMgr HTTPS settings are preserved. **No** (the default) cancels both changes.

Validate without deploying a lab:
`.\vmbuild\tools\Test-GenConfigOfflineRootRemoval.ps1`.

## GenConfig: keyboard input

Mouse-enabled menus ignore native console control-state flags that PowerShell's
`ControlKeyStates` enum does not support. These extra flags no longer terminate
GenConfig; supported modifiers, lock states, characters, and navigation keys
are preserved. Validate without an interactive console using
[`Test-MenuControlKeyStates.ps1`](vmbuild/tools/Test-MenuControlKeyStates.ps1).

## Hyper-V access for the desktop user

Elevated [`New-Lab.ps1`](vmbuild/New-Lab.ps1) startup, including through
`VMBuild.cmd`, ensures the signed-in desktop user belongs to the host's Hyper-V
Administrators group. On hosts with the service and management tools already
installed, membership is initialized before the VMMS readiness check, so a
provider failure does not prevent the access setup. New installations initialize
membership after Hyper-V prerequisites succeed. The target is the user in the
launching Windows session, including RDP, not a different account used to approve
elevation. Group and user membership are resolved by SID, so localized group names
and repeated launches do not cause duplicate additions.

New membership is verified before success is reported. Sign out and back in,
then restart VS Code/Copilot, to refresh the user's non-elevated token. No
desktop user means a logged skip, never a fallback grant to the elevated account.
Lookup, addition, and verification failures stop startup with the error details.
`-WhatIf` skips the addition. Membership grants host-wide Hyper-V management,
not per-lab isolation; full MemLabs deployment still requires elevation. Access
setup does not repair provider failures: an unsuccessful `Get-VM` readiness check
still stops startup.

Validate with
[`Test-NewLabHostPrerequisites.ps1`](vmbuild/tools/Test-NewLabHostPrerequisites.ps1),
which observes the current Windows session and mocks all group changes.

## Copilot / MCP Control

In GenConfig's **Tools** menu, select **[M] Start Copilot / MCP Control**.
Approve the UAC prompt once; keep VS Code and Copilot unelevated.
**[S]** reports Ready/Busy/Stopped and **[X]** stops an idle worker.
The control page shows host, worker PID/version, uptime, request count, last
observed MCP tool activity, current target/phase, and the last operation/error.
Press **[S]** to refresh; this is not an automatic refresh timer. Ready describes
the worker, not proof that Copilot is connected.
Starting from the UI enters a status/stop-only control page until the worker is
stopped, so that same launcher cannot start an uncoordinated deployment.
This interlock remains active if registration or control-page rendering fails:
deployment menus do not resume until a fresh status verifies Stopped.
Closing the UI does not cancel an active VM operation. The worker does not start
automatically after a Windows restart.

The equivalent standalone command avoids initializing a lab:

```powershell
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Status
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Stop
```

Successful Start adds a `memlabs` stdio server to the workspace's
`.vscode\mcp.json` and `.mcp.json` if missing. It preserves other servers
(including WireMCP), JSON comments, inputs, and VS Code trust/tool approvals.
Identical entries are left byte-for-byte unchanged. Invalid configuration,
conflicting `memlabs` entries, and concurrent edits are reported rather than
overwritten. Existing files are backed up as `*.memlabs-control*.bak` on change.
An exclusive file handle covers comparison and writing, preventing an editor's
concurrent save from being silently overwritten; a busy file reports an error
and can be retried. Backups preserve the original bytes and access permissions.
VS Code may still require its normal trust prompt or **MCP: List Servers**
to start/restart the adapter. Moving the checkout requires explicitly updating
its existing adapter path; Start will not silently replace a different entry.

See the [Copilot / MCP operator guide](docs/Copilot-MCP.md) for privileges,
tool arguments, deployment/deletion examples, diagnostics and upgrade recovery.

The adapter exposes status, paged VM inventory, start, graceful stop,
new-domain-member deployment, guarded deletion, read-only redacted diagnostics,
prepared whole-lab replacement, and operation-result tools. Power changes address
one exact VM GUID; stop requires
`confirm: true` and never force-powers off. Start/stop return an operation ID:
poll `memlabs_get_operation` for success/failure and the verified final state.
The last 32 completed operations remain available until worker exit. Busy
workers reject another mutation or shutdown rather than silently interrupting
work. Inventory and power controls are host-wide Hyper-V access, not per-domain
isolation; deployment and deletion have additional ownership restrictions.

`memlabs_deploy_domain_member` requires an existing DNS `domain`, a new
unprefixed `computerName`, and `confirm: true`. Its fixed profile is a fully
provisioned **Server 2025 DomainMember**, 4 GiB startup RAM, 2 CPUs and TPM,
using the existing domain prefix, network and storage root. Existing VM names
or target directories are rejected again after acquiring the host lease.
Poll `memlabs_get_operation` for preparation/provisioning stage and phase.
Success requires Phase 11 completion and an independent guest domain-membership
read; merely creating or starting a VM is not success. Failed new VMs and
protected diagnostics are retained, never silently rebuilt or deleted.
To retry a failed MCP-created domain member, provide its original
`resumeOperationId` with the same domain/name and explicit confirmation.
The protected configuration and administrator-private creation receipt must
prove that operation created the exact retained VM ID from an absent target.
Shared host journals are diagnostic evidence, not ownership authority.
Resume rechecks that identity
inside the mutation lease and continues at Phase 2 without rebuilding.
Unrelated existing VMs, replaced VM identities, and unproven operations cannot
use this recovery path.
Older failures without a private receipt require a separate, explicitly elevated
administrator approval of the exact retained VM ID; MCP cannot grant that
approval or adopt arbitrary existing VMs.

`memlabs_delete_vm` requires an **Off** domain member, its exact `vmId`,
original `creationOperationId`, and `confirm: true` for permanent VM/private
disk/checkpoint loss. A private receipt and original configuration must prove
ownership; completed original deployments are eligible without broadening the
failed-only resume path. Role, state, dedicated directory, reparse points and
all registered VM/checkpoint VHD parent and ISO/floppy references are rechecked under the
destructive host lease. Other VMs must retain their identities, power states
and uptime. No force-off, process termination, DC/domain deletion, arbitrary
paths, backup, directory-service cleanup or shared-infrastructure changes are
performed. Partial deletion remains an explicit failure. A final-result retention
failure also remains explicit while preserving the physical outcome and journal
correlation; it never authorizes replay.

`memlabs_get_diagnostics` reads this account's fixed operation paths without
elevation, including retained deployment jobs and new private deletion results.
It exposes at most 20 redacted structured warning/error records from bounded
log tails, never arbitrary files, raw logs or credentials. Approved shared
redactors and usable historical guest/storage secret material are required;
the sealed per-job input inventory must prove every original file is unchanged.
Missing or empty material, including any one of multiple original storage
configurations, withholds private summaries, notices and log messages
explicitly instead of falling back to rotated credentials. Retained historical diagnostics do
not invent a verified operation result after worker memory has been lost.
Older jobs without that inventory expose safe metadata only.

For a complete replacement, `memlabs_prepare_lab_replacement` first validates
the exact retirement GUIDs and a fixed three-VM **ConfigMgr 2609 + PKI**
configuration without stopping/deleting VMs. It requires the complete old domain
and all other non-DHCP VMs to be explicitly selected; the single Running DHCP
appliance is preserved. The new profile is Server 2025 DC/enterprise CA,
Server 2025 Primary with local SQL 2022/HTTPS MP/DP, and Windows 11 25H2 client.
Approved private media/source hashes, complete configuration validation, signed
setup build and storage dependencies are checked before returning an expiring,
single-use plan. `memlabs_replace_lab` requires that plan and `confirm: true`
for permanent VM/disk/checkpoint loss. It gracefully shuts down all targets,
retires the whole old domain under the destructive lease, then provisions the
new domain under the monitored deployment lease. The existing domain network is
reused without rebuilding/restarting shared DHCP. Partial failures retain
evidence; they never roll back old guest contents or replay a consumed plan.
Actual site build, HTTPS bindings/certificates, CA and client PKI registration
are independently checked; Running alone is not success. See the operator guide
for exact limitations and confirmation/recovery steps.

The optional `DpStaging2509Http` preparation profile instead creates a
customer-aligned 9141-family HTTP primary/SQL 2022 with its normal local DP,
DC, and three **clean remote-DP fixtures** with dedicated 2-GiB F: / 8-GiB G:
data disks. Their creation
receipts are written under the deployment lease and their exact non-OS disk
identities are read back before any experiment. Remote DP roles and disk pressure are
not applied by domain provisioning, and provisioning success never claims the
staging issue was reproduced. This isolates initial drive placement from
runtime behavior without touching customer systems or filling a host/SQL/OS
volume. See the [operator guide](docs/Copilot-MCP.md) for profile boundaries,
baseline-version caveats and evidence requirements.

If native DP fixture provisioning completed but its final observation failed,
`memlabs_verify_lab` can re-verify the existing privately proven lab without
rebuilding it. It verifies the actual domain-authenticated guest principal
before provider access and preserves the original operation history. Empty
provider rows or an authenticated local account are not treated as a media
mismatch or accepted as site-health proof.

Start also pins the tracked MemLabs deployment sources and SHA-256 identities
of available cached images, tools and catalogs into a verified
administrator/SYSTEM-only release. Media bytes are locked, copied and verified
against that approved manifest for each private deployment job; mutable cache
hash markers and initialization caches are never imported. A changed input
requires explicit Stop/Start approval, and tool staging rejects catalog paths
outside its private staging root. The guest credential is sealed separately
at elevated Start together with private storage authentication, not placed in the source archive or read from a writable
checkout after approval. Deployment never loads live writable scripts.
Credentials and raw deployment logs are not returned over
MCP. Headless execution skips unrelated host maintenance, launcher/terminal
appearance and connection-file preparation. Routing prerequisites are checked
read-only, without host-wide network remediation or restart prompts.
Existing Public profiles, VMHost appearance/session settings, and shared
Internet/Cluster/DHCP infrastructure are not reconfigured or rebuilt.
Required domain networking and DHCP ownership/power state must already be
prepared; guest service/domain-join behavior is verified by provisioning.
Legacy switches with blank ownership notes are accepted only when the existing
DC is attached to that exact switch; their metadata remains unchanged.
Existing domain infrastructure is
context, not a rebuild or media-cleanup target. Source changes require an
explicit Stop/Start; restart the VS Code MCP adapter to discover new tools.

Elevation uses a frozen in-memory bootstrap rather than reopening scripts from
the checkout after the UAC prompt. Approved package bytes are verified before
execution, environment lookup is restricted to system locations, and each
installation attempt publishes a protected result with its actual failure.
UI startup uses the same locally scoped bootstrap helpers as the standalone
launcher. Failures stay on a **Retry / Diagnostics / Back** screen instead of
being cleared by the next menu redraw or terminating the launcher. **Retry**
rechecks the complete startup path only when explicitly selected; **Diagnostics**
shows the saved attempt, worker error log, and coordination journal locations.
**Enter/B** returns safely once no worker is running.
Detailed startup results are retained under
`%ProgramData%\MemLabs-CopilotControl\<user-SID>\install-<attempt-ID>.json`.
Coordination failures retain a safe reason, blocking process IDs when known,
and concrete remediation; private command lines and arbitrary operation
exception messages are not copied into the journal. An active lease or another
deployment is never bypassed, force-terminated, or automatically retried.

Read-only pipe/status queries retry transient connection failures at most three
times. Permission, authentication, integrity, and invalid-frame failures are not
retried, nor are VM mutations or shutdown requests with uncertain responses.
A protected runtime record whose PID is absent or has a different creation time
is treated as stale, allowing a new Start without manually deleting state.
Unreadable or malformed process identity is not assumed to be stopped.
Offline startup details are also available without starting or elevating control:

```powershell
pwsh -NoProfile -File .\vmbuild\control\Start-Control.ps1 -Action Diagnostics
```

The unelevated adapter records bounded protocol method names and numeric request
IDs, never request arguments, under
`%LocalAppData%\MemLabs\CopilotControl\adapter.jsonl`. Diagnostics includes that
location. Concurrent adapters serialize account-scoped trace writes and retry
brief file-sharing contention without changing mutation retry rules.
Older-protocol fallback responds exactly once to an unsupported
discovery request before accepting the normal MCP initialization handshake.

Packages are built in protected staging and published only after verification;
an interrupted copy can be retried without an incomplete version directory.
The elevated worker runs only a hash-verified, administrator-owned snapshot
under `%ProgramFiles%\MemLabs\CopilotControl\Packages`, not scripts dynamically
loaded from the writable checkout. Each authorized account has a local named
pipe restricted by Windows SID; remote pipe clients are rejected. The adapter
checks the server PID, creation time, executable, and protected runtime record.
Only fixed, schema-checked host operations are accepted: no arbitrary host commands,
host scripts, executable paths, credentials, arbitrary rebuild or standalone domain
removal. Guarded
deletion is restricted to privately proven, quiescent domain members and their
verified exclusive storage.
Guest notes and passwords are not returned in inventory.

Worker startup/shutdown use a dedicated `ControlLifecycle` classification:
other PowerShell scripts or idle MemLabs windows do not block starting control.
A configuration-free `New-Lab.ps1` menu, including another instance's persistent
`-NoExit` launcher, is not an active-deployment signal and does not block
lease-coordinated VM work either. Explicit legacy configuration/phase/child
invocations and opaque encoded commands retain their conservative activity
checks; actual mutations still acquire the same host-wide lease and verify
their postconditions while holding it.
Native startup and deployment additionally share an activity gate, preserving
parallel native builds. Idle menus release it; **Deploy Now** must reacquire it
before deployment work. MCP lab mutations hold that gate exclusively through
their postconditions and failure diagnostics, closing the idle-menu transition
race without blocking other menus or control startup. A pre-update launcher may
stay open idle, but must be relaunched before deploying to load this protection.
A duplicate worker on the same account endpoint is not started; repeated Start
reuses the existing healthy instance. Other MCP servers are independent.
Protected package installation still takes the existing host mutation lease.
VM changes retain the stricter `LabState` coordination and independent
postconditions, so this startup classification cannot be used for VM targets,
deployments, or destructive operations.
Protected code, private ownership receipts and control state stay
administrator/SYSTEM-writable; no filesystem ACLs are weakened to let Copilot
write privileged code or records. The shared Live Ops journal remains diagnostic
evidence, not an ownership/authorization source.
Any agent can use the dedicated labs from an unelevated session; the Live Ops
agent is optional. `memlabs_run_vm_command` supports general PowerShell, SQL,
files, services and DSC **inside an exact running VM**, through the protected
worker and shared lease with a separately executed Boolean postcondition.
Submitted code is never run as elevated host PowerShell. Destructive work still
records loss/recovery, and missing worker capabilities fail without UAC fallback.
Readiness, installation conflicts, UAC cancellation, and request failures are
explicit errors. Updated worker bytes require Stop followed by Start; in-flight
operations are never swapped to a newer checkout.
Deployment failures retain safe coordination reasons, blocking PIDs and concrete
remediation through the monitor/MCP boundary; private exceptions and raw logs
remain in the protected job directory.
Updated clients retain the legacy request envelope when an older protected
worker has not advertised telemetry support, so Status and Stop remain usable
during upgrades without replaying a mutation.

Tool bundle staging overlays directory contents at their declared destination,
including when another tool already created that directory. Both bundle builders
share this layout, and changed layout fingerprints invalidate older nested
bundles rather than bypassing per-file integrity verification.
Host-staged Edge downloads use short unique temporary MSI names so native
Windows signature verification stays within its path limit in protected
workspaces; official size/SHA-256 and Microsoft-signature checks remain required.

Validate without changing VMs using
[`Test-CopilotControl.ps1`](vmbuild/tools/Test-CopilotControl.ps1).

## RDCMan startup preparation

Launching `New-Lab.ps1` (including through `VMBuild.cmd`) or standalone
`genconfig.ps1` prepares MemLabs' pinned RDCMan 3.12.0.0 before showing the menu.
When installing the pin, when a newer client is running, or when `memlabs.rdg` is missing,
invalid, or saved by a newer client, MemLabs automatically regenerates the RDCMan
and mRemoteNG connection files. An already prepared client is not stopped or
regenerated on every launch.

The pinned executable is resolved from cache or configured storage before closing
RDCMan. Normal close gets five seconds; a blocking dialog triggers force-kill,
followed by confirmed exit before installing or writing files. A previously
running client reopens using the pinned copy under `%ProgramData%\memlabs\RDCMan`,
not the newer Sysinternals binary. If the pin is unavailable, startup warns and
leaves the client and connection files unchanged. `New-Lab.ps1 -WhatIf` skips this
preparation, initialization errors leave files untouched, and internal GenConfig
calls do not repeat it.

Automatic RDCMan refreshes leave the file and running sessions alone when
connection data is unchanged. RAM/dynamic-memory changes and other inventory-only
comment updates do not trigger a restart. Connection, credential, grouping, and
display-name changes still refresh the file; explicit overwrite still rebuilds it.

Connection-file regeneration and domain/server pruning capture one verified live
VM inventory before stopping clients or modifying connection files. Startup shares
that snapshot between both exporters, and recursive pruning does not re-read
inventory after changes begin. Failed reads are logged and stop the operation
without replacing existing data; a genuinely empty host remains valid and can
remove retired connections. `Get-List -FailOnError` requests a fresh read and
rethrows errors without changing legacy callers' logged null-result contract.

Validate with `vmbuild\tools\Test-RdcManStartup.ps1` and
`vmbuild\tools\Test-RdcManEmptyFileRecovery.ps1`, plus
`vmbuild\tools\Test-ConnectionInventorySafety.ps1`.

## Windows Terminal settings safety

Host appearance updates validate the existing Terminal settings, write and
flush a separate file in the same directory, validate that staged JSON, then
atomically replace `settings.json`. The previous file is retained byte-for-byte
as `settings.json.memlabs.bak` beside it. MemLabs writers coordinate through
`settings.json.memlabs.lock`; a detected intervening external edit is not
overwritten. Failed staging or replacement leaves the live settings untouched
and reports a warning without blocking lab deployment. Invalid existing JSON
is not automatically reset or repaired. An interrupted staging write can leave
an unused `settings.json.memlabs-<id>.tmp`, but does not truncate the live file.
These protections do not cover unrelated programs writing settings directly
or filesystem/storage corruption.

## Host ASP.NET Core runtime servicing

`vmbuild\Invoke-Maintenance.ps1` services installed system-wide ASP.NET Core
shared runtimes on VMBuild launch and in the daily **MemLabs Host Maintenance**
scheduled task. This covers runtimes installed outside Chocolatey/WinGet as
well as package-manager installations. It discovers installed stable branches
and architectures from disk, checks Microsoft's release metadata each run, and
installs the latest supported patch in the **same major/minor branch**. It does
not install ASP.NET Core on hosts that do not already have it, downgrade newer
patches, or remove whole runtime branches based on an assumption that they
are unused. ASP.NET Core is a shared dependency, not a standalone application;
its presence alone does not identify which application installed or needs it.

Downloads must match Microsoft's SHA-512 hash and have a valid Microsoft
Authenticode signature. **Security takes precedence over compatibility:**
identified superseded patches must be removed even if an SDK/application still
needs them, a test cycle is active, or installing the required replacement fails.
This can break applications or SDK operations until their dependencies are fixed.
Registered runtime bundles and exact runtime MSI products (including hidden
SDK-owned components) are uninstalled unattended without requesting a restart.
Remaining old files are then removed from their specific version directory,
regardless of installer ownership. SDKs and unrelated runtime families themselves
are not uninstalled.

Within the exact superseded version directory, cleanup accepts managed and native
DLLs (including `aspnetcorev2_inprocess.dll`), runtime manifests/version markers,
and `THIRD-PARTY-NOTICES.txt`. It rejects reparse points, nested directories, and
other unexpected files, uses literal file paths and a non-recursive empty-directory
delete, and clears read-only attributes on known old runtime files. It opens all old files before
deleting any to detect locks and prevent new readers during cleanup. Windows
locks/permissions or unsafe contents require administrator intervention; they
remain explicit failures, not exemptions or successful remediation. Maintenance
does not automatically reboot the host or force-close unrelated applications.
If metadata is unavailable, lower patches can still be removed when a newer
patch is already installed, but latest-version verification still fails.

Success requires the old directories **and matching runtime uninstall entries**
to be absent and the required target's files/version marker to verify. Failed
patching, uninstall/inventory errors, unsupported branches, or incomplete cleanup
fail maintenance even if some old files were removed. Prerelease/unrecognized
directories are preserved with a warning. SDK repair or external installers can
restore removed dependencies; a subsequent maintenance run enforces removal again.

Main maintenance logs and separate `AspNetCore_*.log` installer logs are under
`vmbuild\logs`. The nightly SYSTEM task waits for machine package upgrades before
the final security check. Because WinGet registration is user-scoped, interactive
maintenance also registers a hidden **MemLabs User WinGet Maintenance** task that
runs two minutes after logon, at most once per 24 hours. Normal VMBuild launches
dispatch due WinGet and daily package work to a visible background maintenance
window instead of waiting before opening the app. Both background entry points
run the final ASP.NET Core security check after their package work.
The Chocolatey `pwsh` version lookup allows 60 seconds **without log movement**,
with a 10-minute maximum total runtime. It streams stdout/stderr to disk and uses
Chocolatey's `--log-file` option for an attributable `ChocoSearch_*.native.log`.
Changes in size or last-write time of these three query logs reset the inactivity
timer; shared host-log activity cannot keep an unrelated search alive. Longer
active searches report their elapsed time and last observed log movement.
On timeout, maintenance collects a `ChocoSearch_*.diagnostics` directory **before**
stopping the query by process ID. It contains query logs, tails of
`chocolatey.log`/`choco.summary.log` and their numbered rotations, and `summary.json`
with the timeout reason, PID, command, user/session, elapsed/idle times and
per-log progress observations. Shared logs are labeled as host context, not proof
of query progress. Collection is bounded to 10 shared logs, 4 MiB per file and
32 MiB per run; the newest three failure directories are retained. Missing,
locked or truncated logs and collection errors are reported without replacing
the original timeout. A timed-out lookup fails daily upgrades without starting
installers or recording successful completion; final ASP.NET Core verification
still runs. These limits apply to the version lookup, not package installers.
Host and package maintenance mutexes explicitly allow SYSTEM, local Administrators,
and their creator, including in separate WinGet/Chocolatey upgrade windows. Existing
mutexes are opened with only the wait/release rights when full control is unavailable.
If a maintenance mutex cannot be opened, guarded work is skipped and the run reports
failure instead of running without serialization. An older process can retain an
incompatible mutex ACL until its last handle closes; let that process finish, then
rerun maintenance to create the lock with the updated permissions.
WinGet maintenance enables verbose native logging. Failed invocations preserve a
run-specific `WinGetUpgrade_*.diagnostics` directory alongside the console log,
including `summary.json` with the original failure, executable, user/session,
PowerShell version, environment paths, and native-log collection warnings. It copies
packaged WinGet logs modified during the failed run from the maintenance user's
`Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir`.
Collection is limited to 10 files, the last 4 MiB per file, and 32 MiB per run;
the newest three failure directories are retained. The summary distinguishes
upgrade logs from concurrent commands and explicitly reports when no matching
native upgrade log exists. Collection errors never replace the original WinGet
failure or mark it successful. Native log collection does not search other user
profiles; if WinGet uses a different location, check `winget --info` as that user.
Applications already using a runtime may require restarting to load patched
files, and a vulnerability report may not clear until its next inventory scan.
Validate without changing host packages using
`vmbuild\tools\Test-AspNetCoreMaintenance.ps1`,
`vmbuild\tools\Test-MaintenanceScheduledTask.ps1`, and
`vmbuild\tools\Test-WinGetMaintenance.ps1` under PowerShell 7 and Windows PowerShell 5.1.
`vmbuild\tools\Test-PwshUpgradeDetection.ps1` also exercises a real delayed query
without installing or upgrading host packages.

## Skipping an unreliable test family

Use `-SkipTest` to exclude one or more test families from a curated run:

```powershell
.\vmbuild\Start-Test.ps1 -All -SkipTest CSTest5
```

The option also applies to `-Suite` and `-Continuous`. Skipped families are
reported separately and are not recorded as completed tests. Unknown family
names fail immediately instead of being silently ignored. CM media mounting
also suppresses guest-probe noise while a target VM is powering on and starts
an off target once when attached media needs to be enumerated.

## Main-to-develop maintenance qualification

### Emergency deployment-only mode

Use **`-SkipTests`** only when deployment scenarios must continue without test
validation:

```powershell
.\vmbuild\Start-Test.ps1 -All -MainToDevelopExpansion -SkipTests
.\vmbuild\Start-Test.ps1 -Test CSTEST8 -SkipTests
```

The switch also works with `-Suite`, `-Continuous`, and the direct expansion
runner. It is separate from singular `-SkipTest`, which excludes named families.
It skips VM-note compatibility, regression preflight, maintenance qualification
and recovery/fault injection, guest/domain/stage validation, and deployment
**Phase 11**. Deployments receive the existing `-SkipValidation -SkipPhase 11`
options, including historical pinned revisions and automatic restarts/resumes.
Actual deployment failures still fail; source pinning, required configuration
materialization, saved VM/disk identity guards, mutation locks, and normal
successful-scenario cleanup remain in effect.

Existing checkpoints can be continued without resetting the lab. Interrupted
auxiliary steps are recorded as **skipped**, not passed. A deployment already
finished before its pending postcondition gate is retained without replaying it.
If recovery was interrupted, injected faults may remain; emergency mode does not
repair or certify them.

Results/history are explicitly **unqualified**, and the checkpoint records
`TestsSkipped`, `EmergencySkipTests`, and skipped steps. Continue such a checkpoint
with `-SkipTests`; use a fresh state root for a fully qualified cycle. Returning
to normal mode cannot silently turn emergency completion into passing coverage.

### Normal qualification

`Start-Test.ps1 -MainToDevelopExpansion` (also `-Suite Upgrade`) automatically
qualifies maintenance as part of the pinned main-A / develop-B+ cycle:

```powershell
.\vmbuild\Start-Test.ps1 -All -MainToDevelopExpansion -CrossRevisionPlanOnly
.\vmbuild\Start-Test.ps1 -All -MainToDevelopExpansion
```

- Before live candidate work, the pinned develop worktree must be clean, its
  shipped DSC archive must match its source/build receipt, and the focused
  maintenance, console, ODBC, Phase 11, receipt, and expansion-runner regressions
  must pass. The **first regression** is `Test-MainToDevelopExpansionRunner.ps1`.
  It checks complete multi-VM maintenance scopes in fresh ordered dictionaries
  and restored checkpoints, then runs workflow-receipt regressions under
  PowerShell 7 and Windows PowerShell 5.1 and Phase 8 diagnostic regressions
  under PowerShell 7. These exercise real file-lock contention, bounded append
  retries, and recovery of the final snapshot. All three burn-in defects fail
  preflight before any VM deployment. The regression inputs and their production
  helpers are included in the pinned source digest.
  To run this initial gate alone without changing Hyper-V:

  ```powershell
  pwsh -NoProfile -File .\vmbuild\tools\Test-MainToDevelopExpansionRunner.ps1
  ```

  The Windows setup-readiness regression also runs with real
  background jobs under both PowerShell 7 and Windows PowerShell 5.1 before VM
  mutation, with separate required receipt cases for the two engines. Its test,
  command wrapper, shared probe, and phase wiring are included in the pinned
  source digest. A failure or missing engine blocks the candidate preflight.
  Console framebuffer regressions also run as separate required cases on both
  engines, with their helper, test, and collector sources included in the digest.
  They verify raw and validated length-prefixed RGB565, pixel orientation/stride,
  black-frame reporting, and rejection of malformed frames.
  The CIM proxy-temp regression also prevents cleanup from deleting shared
  proxy directories that may still back other live PowerShell sessions.
  Setup-diagnostic cold-launch checks verify omitted/explicit destinations and
  collect/repair routing through real `-File` launches under both engines, with
  VM operations replaced by no-op reports.
  Cancellation preflight uses windowless native child processes and verifies
  that no console is attached, while still checking parent/descendant teardown
  and checkpoint preservation.
- Before expanding an exact-main baseline, develop runs **existing-site**
  maintenance without replacing the guest's legacy deployment configuration.
  Independent checks verify ODBC registration/DLLs in both registry views,
  installed MSI/cache state, live-site console policy, and the exact
  domain-qualified Full Administrator. A second maintenance run must add no
  attempts for the three implicated fixes. Target deduplication uses saved VM
  names rather than dictionary properties and rejects conflicting GUIDs.
  A CAS/standalone Primary in the baseline fixture independently requires CM
  coverage in baseline and postcondition receipts; losing that VM cannot
  turn a CM family into a successful N/A receipt. Previously completed CM
  families with a DC-only/N/A gate fail instead of being skipped as qualified;
  use a fresh state root to requalify them.
- Each develop fixture/pass gets independent readiness checks before being
  checkpointed complete. VM/disk lineage and domain SID checks remain enabled.
  Disk identity capture re-enumerates attachments around parent-chain resolution
  because successful Phase 11 checkpoint deletion starts a live merge in the
  background. Disappearing AVHD/AVHDX files or changing attachments retry the
  entire inventory up to 12 times, with five seconds between attempts, rather
  than retaining a stale path or a partially resolved inventory. Stable disks do
  not wait. Missing base disks, unreadable existing disks, parent-chain cycles,
  and persistent instability still fail; saved VM IDs, controller slots, and
  resolved base-VHD lineage are never replaced by guessed filenames.
  The entire extra `Assert-DomainJoinedVmHealth` test is bypassed on both new
  deployment and completed-stage resume paths. Its membership, `nltest`, DNS,
  and convergence-retry loop do not run; the runner prints an explicit `BYPASS`
  notice. Phase 11's own deployment validation remains unchanged. This is reduced
  independent coverage, not a successful result for the bypassed test.
  First-pass expansion VM/disk and applicable domain identities are persisted
  before maintenance gates and stage completion, so the second pass can verify
  the same machines. Resume validates saved identities instead of replacing
  them with the current inventory. Completed first-pass stages from older
  checkpoints that lack these identities capture them only after live stage
  and VM identity validation; this does not prove pre-capture continuity.
- Before retained-VM validation or live maintenance, the runner verifies saved
  VM identity and prepares domain-joined targets even when a deployment stage
  is skipped. An `Off` VM is started once by its verified Hyper-V object;
  `Starting`/`Stopping` transitions are observed without reset or hard power-off.
  Each target has a ten-minute readiness budget, including bounded PowerShell
  Direct probes by VM GUID that verify computer, user, and DNS-domain identity.
  The user comes from the authenticated Windows token, not a potentially stale
  `USERNAME` environment variable. Identity mismatches report expected and actual
  fields, the authenticated principal, environment username, result count, and
  credential name instead of hiding which check failed.
  A wrong authenticated user/domain rejects that session and tries the remaining
  exact credentials or a fresh session within the existing readiness budget; it
  never accepts the wrong account. Wrong guest names or duplicate replies still
  fail immediately. Persistent identity failures retain each credential's evidence
  in the timeout, and success names the credential and principal actually verified.
  Saved, paused, critical, replaced, or persistently unready VMs fail explicitly.
  START/WAIT/PASS output records the target GUID and power/transport evidence;
  existing domain SID, DNS, disk, and maintenance checks still run afterward.
  This also handles a graceful shutdown finishing after an
  earlier runner has exited. It does not certify the original reboot cause.
  Legacy VM notes without a NetBIOS domain name reuse the exact name from the
  matching saved baseline/expansion domain identity, allowing the NetBIOS
  credential fallback when a guest rejects UPN authentication. Conflicting
  saved names fail explicitly; no DNS-label guess is used. Readiness timeouts
  retain the latest transport error and PowerShell error ID for every attempted
  credential across polls, even if the deadline interrupts the final credential
  pass. The runner regression exercises this boundary with a controlled clock
  and executes the guest identity probe in Windows PowerShell 5.1.
  General `Get-VmSession` connections do not guess an English built-in
  administrator name. Callers must supply the intended account name, including
  renamed or localized built-in accounts; configured bootstrap credentials and
  domain-identity restrictions remain unchanged.
- The host publishes and verifies the workflow RunId before launching DSC, not
  after a potentially long-running start call. Phase 8/9 cannot start without
  that verified identity. Workflow failures publish an atomic, RunId-bound
  failure receipt. Local and
  cross-node DSC receipt waits reject the matching failure immediately; the
  host also reads it independently so overwritten status text cannot hide it.
  Stale failures do not poison a replacement invocation. Elapsed-only receipt
  updates remain visible but do not reset progress/stall clocks, and receipt
  dependents track the actual owner VM. Existing bounded CIM-memory recovery
  still takes priority over the terminal-failure status.
- Phase 8 timeline writes retry transient exclusive-append contention. Exhausted
  writes warn and back off without disabling subsequent or final snapshots;
  final-capture failures are warnings too, not INFO-only evidence loss.
- Once per candidate revision, a scoped CAS or standalone Primary runs the
  recovery matrix: missing legacy/current MSI source and installer cache,
  advertised/missing registration, missing console version metadata,
  preservation of a newer console without launching setup, administrator-role
  removal/regrant, a real failed attempt followed by the one-minute retry with
  evidence saved first, signed-package identity rejection without changing
  MSI/driver state or success stamps, and recovery using the actual shipped
  DSC resource. Side-by-side ODBC Driver 17 must remain unchanged.

These are **disposable-lab tests**: the matrix deliberately removes ODBC MSI
sources/cache/registration and temporarily changes guest console/configuration
and administrator state. Only explicit saved VM names/GUIDs are targeted; it
does not select unrelated host VMs. It restores the temporary configuration and
console-version fixtures and creates no qualification checkpoints. Expect
additional Microsoft MSI downloads/install time and at least one intentional
60-second retry. The configured setup administrator must be able to manage
ConfigMgr and must not be the administrator whose role is removed.

Machine-readable JSON receipts are saved as `*.qualification.log` under
`vmbuild\logs\CrossRevision\Maintenance` for normal log collection. They record
the pinned revisions, source/module/archive hashes, VM identities, individual
case results, and recovery evidence. Checkpoint state stores their SHA-256
checksums. Missing, stale, dirty-source, incomplete, or changed receipts block
family completion and cleanup; failures retain the VMs.
On a rolling run, completed families are checked against the required cases in
their own pinned Git revision, not a newer candidate's expanded case list.
The runner reads literal case lists from Git without executing historical code;
missing history or an unreadable contract fails closed. Current candidate
preflight still requires every current case, and historical receipts cannot
substitute for it. Receipt checksums, source identity, targets, statuses, and
CM recovery coverage remain enforced. Case-list failures report the candidate,
expected/actual counts, and missing, unexpected, or duplicate names.
Runner failures also record the error ID, source position, script stack, and
current step in checkpoint `LastErrorDetails`, and print the source/stack beside
the failure. Missing VM identity entries fail explicitly before Hyper-V calls
rather than surfacing an empty `Get-VM -Name` argument.

Receipts use short, unique temporary names in the same directory for atomic
replacement, without appending a second GUID to the destination filename.
The runner budgets both scoped target-input and receipt paths to fewer than 260
characters for Windows PowerShell 5.1. Existing readable filenames stay unchanged
when both paths fit; longer names use a readable prefix (when space permits) and
the full step key's SHA-256 hash. Full step keys and revisions remain in checkpoint
state and receipt contents. Resume also recognizes legacy scoped input filenames
and retains them when retrying with bounded paths. Roots too long to accommodate
the hash fail explicitly with guidance to shorten the repository or state root.

NOCM families record explicit `NotApplicable` recovery cases and **do not**
qualify the CM recovery matrix. Include a CM family to claim that coverage.
Interrupted maintenance resumes its original scoped stage before deployments
continue; do not advance its qualification candidate until that stage has
completed. If a retry is blocked because develop has advanced, keep the current
runner checkout and rerun the same selection with `-DevelopRevision` set to the
saved checkpoint revision. This retains host-side runner fixes while pinning the
qualification worktree and receipts to the interrupted candidate. Do not check
out the old runner or reset a retained lab just to bypass the guard. `Start-Test`
refreshes develop at the next family boundary as usual.
An interruption during retained-VM readiness can precede qualifier receipt
creation. Resume uses the original saved VM-name/GUID scope and checkpoint mode
in that case; missing scope or a mismatched candidate still fails, and the full
pinned qualification must pass before the step completes.
Interrupted deployments finish before new maintenance faults are injected. Older
checkpoints that have already expanded or cleaned a family cannot establish
this coverage: remove the old family lab and use a fresh
`-CrossRevisionStateRoot`. A rolling multi-revision burn-in remains diagnostic,
not a substitute for a fresh pinned qualification cycle.

Validate the receipt/gating contract with
`vmbuild\tools\Test-MaintenanceQualification.ps1` and the existing
`vmbuild\tools\Test-MainToDevelopExpansionRunner.ps1` regressions.

Runner regressions also account for the real harness holding the host mutation
lock during preflight. The log-recovery CLI must reject that concurrent context
and leave evidence untouched; when the lock is available, its normal log
migration is verified. Preflight never releases or weakens the production lock.

## Deployment resume preflight

Phase 0 verifies live Hyper-V inventory before preparing VMs. Runs that skip
Phase 1 (`-StartPhase 2` or later, `-Phase` without 1, or `-SkipPhase 1`) fail
if required lab VMs are missing. Hidden/external dependencies must exist even
on a new deployment. The existing AADClient automatic Phase 1 recovery remains
available. Missing ordinary VMs remain allowed when Phase 1 is scheduled to
create them. Failed Phase 0 preparation does not run incomplete-VM cleanup.

Existing `OSDClient` VMs are PXE targets, not Windows guest-readiness dependencies.
Phase 0 applies requested CPU/RAM changes without starting powered-off targets
or probing Windows heartbeat, PowerShell Direct, or guest paths. A running
target stopped for hardware changes is restarted without Windows readiness
checks, including when an update fails. Live Hyper-V reads verify the VM identity,
CPU/RAM settings, and original power state before success is reported. An ignored
hardware write cannot pass preparation. Saved/paused targets remain untouched
unless hardware changes are requested, in which case preparation fails with
instructions rather than discarding their state. Already-dynamic running targets
defer deployment-floor adjustments until they are off; those pin-only changes
neither interrupt PXE nor enter the potentially blocking live `Set-VMMemory`
path. Enabling a newly requested dynamic-memory policy still uses a controlled
stop/update/start.

Recognized transient Hyper-V/RPC errors and empty VM reads retry at most three
times, five seconds apart; permanent errors fail immediately. Power transitions
receive at most six observations, five seconds apart, and hardware readback
mismatches receive at most three observations. Stop/start use the existing bounded
power-control recovery helpers, not Windows boot probes or repeated guest resets.
Graceful-stop waits are 30 seconds per attempt; start retains the shared helper's
memory-pressure backoff, mount recovery, and diagnostics.
Logs include the operation, retry/observation count, VM identity/state, heartbeat
(diagnostic only), requested/actual hardware, recovery errors, and elapsed time.
Exception HRESULT chains support transient-error classification on localized
hosts. A failed update remains a failure even if power recovery succeeds; any
partially applied hardware is reported and can be reconciled by an idempotent
retry rather than an automatic rollback.
Missing/replaced VMs, failed writes, and failed power recovery never become
success. Resuming Phase 0 cannot recreate a VM after a failed inventory lookup.
Ordinary Windows VMs retain their guest-readiness checks. Initial OSD VM creation
remains in Phase 1.

Resume reboot checks query the ConfigMgr ClientSDK only when the `CcmExec`
service is installed, but that shared service alone does not prove a full client
is installed. A missing SDK namespace/class on a registered management point is
classified as `ManagementPointOnly` only when neither Windows uninstall registry
view registers the `Configuration Manager Client` product. Hidden MSI entries and
custom installation directories are supported. Working SDK results always take
precedence; Windows reboot markers remain actionable on MP-only hosts. Registry
read failures and SDK access-denied errors are never treated as client absence.
Installed clients receive a read-only, 60-second readiness window per probe:
service startup and SDK access-denied/missing-namespace/class responses retry
every five seconds. Each of the two remote probes has a
90-second job timeout. Persistent unreadable client state still fails preparation;
it never becomes "no reboot needed." Errors identify the service state and CIM
failure, and successful checks log client availability, call count, and elapsed
time. Nonzero SDK return codes and incomplete results fail explicitly. The probe
does not start services or change permissions.

Phases 8 and 9 also check their DSC targets before snapshots or CM media
preparation. Missing-node preflight failures stop dispatch. Job-wait exceptions
and missing or malformed phase tallies fail the phase instead of advancing to
maintenance. Logs identify the missing targets or result-validation failure.

Validate with `vmbuild\tools\Test-PhaseFailurePropagation.ps1`,
`vmbuild\tools\Test-AutomatedResumePreparation.ps1`, and
`vmbuild\tools\Test-OsdClientResumePreparation.ps1`.

### Windows client setup readiness

Ordinary Windows-client deployments require complete machine-setup state before
advancing. A successful native `OOBEComplete` Windows Welcome signal still passes
the normal completion path. There is also an explicit unattended-machine-ready
state, `MachineCompleteAwaitingFirstLogon`, for a guest that has not started its
first-user OOBE. This requires **all** of:

- `IMAGE_STATE_COMPLETE` and numeric zero `SetupType`, `SystemSetupInProgress`,
  and `OOBEInProgress`.
- A successful native API query reporting incomplete, with the WinRT
  `SystemSetupInfo` OOBE lifecycle API reporting exactly `NotStarted`.
- Numeric `setup.exe` child completion state `3` and readable active/pending names.
- A successful bounded process query finding no setup, OOBE UI/execution,
  CloudExperienceHost, WWAHost, or first-logon-animation hosts. The exact
  `CloudExperienceHostBroker.exe` support broker is still recorded but does not
  alone prove active OOBE once every other machine/API guard has passed.

`OobeProcessCount`/`OobeProcesses` retain every observed matching process;
`OobeBlockingProcessCount` distinguishes execution/UI hosts from the resident
support broker. A broker alongside any blocking host remains blocked. The host
also validates the observed count/names, so an unknown process cannot be hidden
behind a zero blocking count.

This classification permits unattended deployment before interactive first logon;
it does not claim native OOBE completion. `InProgress`, active OOBE processes,
incomplete machine setup, conflicting API signals, missing/malformed values, and
API/query errors remain blocked. `IMAGE_STATE_COMPLETE` alone is insufficient:
failed user OOBE can still re-arm setup or change the computer name.

The mandatory client gate runs after fresh-VM machine readiness, before
retained-VM resume reboot checks, and again after any required resume reboot.
It uses a 30-minute polling deadline, bounded guest-command probes, and reports
the setup flags, native/WinRT OOBE states, child completion, process evidence,
active/pending names, and read errors.
Malformed responses also report envelope/setup-state object counts and types,
plus missing or invalid field names, without dumping guest payloads.
Late replies cannot pass after the readiness deadline. Unknown, missing,
malformed, or incomplete client state never passes because
a settle timer expired. The gate itself never reboots, deletes, rejoins, or
changes setup registry values. Failed retained-VM/Phase 0 preparation leaves
the existing lab intact. Fresh Phase 1 builds still follow normal failure
cleanup: use `New-Lab.ps1 -KeepFailedVMs` when investigating creation/setup
failures so the created VMs survive for diagnostics.
The legacy machine-OOBE wait cannot bypass this additional client gate.

Phase 2 adds read-only backstops before client rename and domain join, including
workgroup-client rename. Domain controllers and member servers pass immediately
after OS classification without client setup-registry or native OOBE checks;
intentional AAD OOBE, PXE/OSD, Linux, and migration preparation retain their
existing behavior. Domain-member rename verification reads the active registry
name, recognizes an already-staged pending rename, and requests a reboot only
after verifying the pending name. Failed or ignored rename writes fail explicitly.

Validate with `vmbuild\tools\Test-WindowsClientSetupReadiness.ps1` plus the existing
resume, OSD/PXE, and base-image staging regressions. The readiness regression uses
real background jobs to verify that the guest-command wrapper returns exactly one
result envelope, preserving client/server setup state and guest failure diagnostics.
The pinned main-to-develop candidate preflight runs this regression automatically
under both PowerShell engines; neither engine's result can substitute for the other.
OOBE repair qualification remains stricter: deployment readiness awaiting first
logon cannot substitute for full native OOBE completion and stability checks.
The shared helper ships as a loose `DSC\phases` script, not inside the module-only
`DSC.zip`. Deployment staging refreshes the whole DSC folder when its payload
signature changes; update the full folder rather than replacing only the ZIP.

### Windows setup failure diagnostics

A running VM and healthy Hyper-V heartbeat do not prove that Windows setup
completed. If a guest displays a setup failure page, use Shift+F10 to inspect
its setup state and Panther logs before attempting rename, domain repair, or
setup-registry changes.

When the guest console is unavailable, stop deployment/test retry loops and run
the following from an elevated PowerShell prompt on the VM's Hyper-V host:

```powershell
.\vmbuild\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName CST-W11CLIENT1 -AllowTurnOff
```

The collector targets one exact VM and holds the host mutation lease; an active
test/maintenance owner causes an immediate refusal. It requests graceful
shutdown for up to 90 seconds. `-AllowTurnOff` explicitly permits hard power-off
if shutdown fails or the VM is saved/paused; omit it to prohibit that fallback.
The VM is left **off**, not restarted. Only the VM's active disk paths are
mounted, read-only and without drive letters. Existing host mounts are refused.

Console screenshots are automatic. Before stopping a running/paused VM, the
collector captures its console through the Hyper-V framebuffer API using the
exact VM ID; it does not capture the host desktop or require guest credentials.
`Console-BeforeStop.png` and capture metadata are included in the protected ZIP.
Off/Saved VMs have no available live framebuffer and are explicitly recorded
as unavailable, not as successful screenshots. Blank/black frames are retained
as evidence; API or rendering failures make the evidence partial rather than
preventing the remaining setup-log collection.
Raw RGB565 and a four-byte big-endian total-length-prefixed provider layout are
supported. The latter is accepted only when the declared total exactly matches
the buffer and the remaining bytes exactly match the requested pixel dimensions.
Layout, source-byte count, and prefix size are recorded; black-frame detection
examines only pixels. Unknown/truncated/mismatched buffers remain explicit errors,
with dimensions and first/last DWORDs rather than blindly trimming extra bytes.
On decoding failures, buffers up to 16 MiB + 64 KiB are preserved unchanged as
`.rgb565.bin` with a `.rgb565.json` dimensions/error sidecar in the protected
evidence directory. These are diagnostic data, not successful screenshots.
The same bounded, resolution-capped capture helper is used by
`vmbuild\tools\Save-VmConsoleScreenshot.ps1`.

Collection and repair validate their Hyper-V, Storage, event-reader, and archive
modules/commands before shutdown, mounting, exports, or guest changes. A failed
dependency check leaves VM power and disks untouched and reports the original
load error. `-WhatIf` skips the explicit dependency preflight as well as VM changes.

If module loading names a missing `remoteIpMoProxy_*.format.ps1xml`, retry from a
fresh elevated Windows PowerShell 5.1 process rather than reusing the affected
PowerShell 7 session. From the repository root:

```powershell
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass `
    -File .\vmbuild\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName CST-W11CLIENT1
```

MemLabs retains missing CIM temp-parent recreation and stale-proxy reset.
When more than 200 shared `remoteIpMoProxy_*` directories accumulate, startup
reports the cleanup requirement but does not automatically delete them.
An old proxy may still be required by a live process. A clean process avoids
already-stale in-memory module references; recreating an empty directory does
not restore a missing format file.

Cleanup remains available as **explicit maintenance**. Stop deployments and
close other PowerShell-hosting applications, then start a fresh elevated
`powershell.exe -NoProfile` window directly, not from an existing PowerShell
session. From the repository root, preview before approving deletion:

```powershell
.\vmbuild\tools\Clear-CimProxyTempFolders.ps1 -WhatIf
.\vmbuild\tools\Clear-CimProxyTempFolders.ps1
```

Deletion requires the host mutation lease and refuses known other PowerShell/ISE/
remoting hosts, remoting sessions, or locally loaded proxy/CIM-producing modules
(including DHCP and Storage). These checks
do not identify every possible application embedding PowerShell; stopping those
applications is also a maintenance prerequisite. The existing >200-folder and
one-hour age safeguards remain. Only direct, non-reparse proxy directories with
both creation and last-write times older than one hour are eligible; activity
and directory eligibility are checked again before each deletion. Only flat
proxy folders are removed; nested directories or reparse contents require
manual inspection instead of recursive traversal.

When `-Destination` is omitted, its default is resolved from the tool's directory
after script parameter binding so fresh Windows PowerShell 5.1 `-File` launches
work correctly. An explicitly supplied destination is not replaced. Validate
this startup contract with `vmbuild\tools\Test-SetupDiagnosticDefaults.ps1`,
which also runs automatically in pinned-candidate preflight.

The protected archive path is printed under `vmbuild\logs\setup-diagnostics`
by default. It contains setup/domain-join logs (at most 20 MiB per file, retaining
the newest bytes and encoding marker when truncated), selected offline
setup/name/domain registry values, and a manifest of missing evidence/errors.
Setup, System, Application, DSC, user-profile, Winlogon, AppReadiness, AppX
deployment, Task Scheduler, CloudExperienceHost, Shell-Core, and AppModel
event summaries contain at most 80 selected records from the latest 1,000
records per log. Application summaries include profile and Winlogon failures.
Raw event XML is retained even when the host cannot format a guest event's message.
The collector checks both singular `User Profile Service` and legacy plural
`User Profiles Service` channel filenames. It also discovers existing OOBE,
authentication UI, profile/logon, AppX/AppModel, shell, device-registration,
modern/enterprise-deployment, AppLocker, and Code Integrity channels rather than
assuming every Windows build uses identical channel filenames.

`EventLogs` preserves the **full retained EVTX files**, independent of JSON
summary filtering and record limits. `Manifest.json` maps each short output name
to its original channel filename and records missing/read/copy outcomes.
Raw events are limited to 64 MiB per file, 256 MiB total, and 64 channels;
exceeding a limit is explicit partial evidence, never a silently truncated EVTX.
Security is not copied wholesale: `UserOobeSignIn-events.json` queries only
defaultuser0 and the configured local autologon account's sign-in success/failure
events (4624/4625), retaining up to 1,000
matching records. Hitting that limit is reported as partial. Empty results do
not prove that sign-in succeeded or that the guest had auditing enabled.

Existing Panther setup ETLs are retained whole up to 64 MiB each/128 MiB total.
CBS, DISM, and legacy userenv text logs are included when present, with the same
20 MiB text-log limit. Relevant FirstLogonAnim, OOBE, CloudExperienceHost,
Winlogon, msoobe, and WWAHost WER `Report.wer` files are collected from ReportArchive
and ReportQueue: at most 1 MiB per report, the newest 64 matching reports per
location, and 64 MiB total. Unrelated reports and WER memory dumps are excluded.
Disabled/unavailable channels cannot supply events retroactively; collection
does not enable tracing or restart Windows to manufacture missing evidence.
Volume-GUID paths are passed literally to the event reader. A query that
silently returns no records without an explicit empty-log status is reported
as missing/unverified evidence, not as a clean empty event log.
Bare volume-GUID roots are normalized to include their required trailing
backslash before native attribute checks; .NET Framework's `DirectoryInfo.Parent`
can omit it in Windows PowerShell 5.1.
Raw registry hives and unattend XML are excluded; private hive copies are
read using the system `offreg.dll` offline-registry library and removed after
inspection. No hive is mounted into the host registry. This supports OS hives
with different key security descriptors, which `RegLoadAppKey` does not.
Selected first-logon animation, autologon-progress, and user-OOBE settings are
also collected; Winlogon passwords and full unattend files remain excluded.
`AppxPrerequisiteInventory.json` adds read-only Runtime 2, Start Experiences, and
selected system OOBE/shell package-folder checks, manifest identities, and declared
framework dependencies. AppReadiness event 319 Runtime 2 package IDs are checked
against their exact expected manifest paths, retaining event timestamps so
inherited reference-image events can be distinguished from fresh failures.
Reads are limited to 64 matching folders per location, 1 MiB per manifest, and
128 dependencies per manifest; reparse points and XML DTDs are rejected.
Manifests are parsed from read-only file streams, so mounted volume-GUID paths
are not mistaken for XML source URIs.
Filesystem attributes distinguish missing paths from read errors on both
PowerShell engines while preserving the reparse-point refusal.
This inventory does not export manifests, per-user registration databases, or
user profiles, and it does not change packages or permissions. It is not a DISM
provisioned-package inventory or proof that a missing old version caused the
stall: a newer installed version can make an old preregistration entry stale.
Inventory read/parse failures are explicit partial evidence, while absent folders
and manifests are recorded as observations.
`FirstLogonConfiguration.json` adds SFAP profile/cache-file presence, size,
creation/modification times, owner/group SIDs, and DACLs. It records metadata
only (up to 32 profile directories/32 files each), never cache bytes. It also
extracts allowlisted `CopyProfile`, OOBE, local-account-name/group, and autologon
settings from available answer files; raw answer files, command lines, and
password values remain excluded. Oversize/malformed/DTD-bearing XML and
metadata-access failures are explicit partial evidence.

The offline registry allowlist includes the actual autologon SID,
`SystemAutoLogon`, shell/userinit, and selected LogonUI identity fields.
`WinlogonCredentialMetadata` uses a native **sizing-only** query for
`DefaultPassword` presence/type/byte length; it never reads that value's data.
Use a fresh PowerShell process after updating if an older native reader type
is already cached in the current process.

Security account lifecycle events for those scoped local accounts (4720/4722/4723/4724/4725/
4726/4738) are retained separately from its sign-in events. A filtered Winlogon
authentication summary retains event 1/2 history, including `Win32Status`,
independently of the general 80-record summary.
`FirstLogonFindings.json` builds a UTC timeline and flags interactive
defaultuser0 wrong-password audits (`4625`, substatus `C000006A`, logon type 2).
It temporally corroborates them with Winlogon result `1326` within five seconds.
Account-specific failure counts and corroborated account names are also recorded,
so a trial that signs in as the existing lab administrator does not hide its
authentication failures behind a defaultuser0-only filter. Unsafe/domain-qualified
autologon names are not interpolated into the XPath; the audit gap is reported
explicitly while defaultuser0 collection continues.
This is observed audit evidence, not password recovery, a live OOBE-ready
classification, or proof that an SFAP cache caused the failure. Missing/empty
audits do not establish healthy sign-in or enabled auditing.

The manifest identifies this implementation as `CollectorVersion=10` and
`RegistryReader=offreg.dll`.
An unavailable library or unreadable copy is reported as a collection error,
not proof of guest registry corruption. Console images and logs can contain
visible guest data or other sensitive details:
review the archive before sharing it. Partial or failed collections are
explicitly identified; unresolved disk-detach failures require manual cleanup
before restarting the VM. `-WhatIf` previews without stopping or mounting.

### Read-only collection directly from a VHDX

An exported/copied, detached OS disk can be inspected locally without importing
or booting its VM. In elevated PowerShell on a Windows machine with the Hyper-V
disk and Storage tools:

```powershell
.\tools\Get-WindowsVmSetupDiagnostics.ps1 -VhdxPath 'C:\Evidence\ADA-W11CLIENT1_OS.vhdx'
```

Extract a ZIP first and point at the actual `.vhdx` (or active `.avhdx`, with
its complete parent chain available). This mode is mutually exclusive with
`-VmName`, live probes, hang dumps, repair, guest credentials, and power options.
It does not invoke VM inventory/power/console operations or load guest credentials.
The disk is mounted **read-only, without drive letters**, using the same evidence
pipeline as VM collection. Already attached disks are refused rather than
borrowed, stopped, or detached. Only the owned mount is dismounted, and final
state is reported as `Detached`; an unverified detach is explicit failure.
`-Destination` and `-WhatIf` remain available.

Offline inspection cannot reconstruct a stopped process's memory or validate
Windows first-boot authentication/readiness. The guided image comparison still
requires fresh generalized copies and actual VM boots; changing an already-failed
disk offline would not by itself establish prevention or recovery.

Validate the collector's mocked Hyper-V/storage safety contracts with
`vmbuild\tools\Test-WindowsVmSetupDiagnostics.ps1`. It also exercises disposable
uniform/mixed-security hive fixtures and isolated mutex contention; it does not operate
on real VMs or load host registry hives.
Package inventory is also tested through real local volume-GUID aliases of
disposable fixture files, including the production collection/archive path.
Validate framebuffer conversion, exact VM targeting, unavailable/black-frame
handling, and capture-error reporting with `vmbuild\tools\Test-VmConsoleScreenshot.ps1`.

### Optional read-only live first-logon probe

For an intact Windows client stalled at first sign-in, add `-IncludeLiveProbe`
to the same collector command:

```powershell
.\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName ADA-W11CLIENT1 -IncludeLiveProbe
```

The default remains offline-only. The opt-in mode accepts **Off or Running**
VMs, starts only the exact selected Off VM, allows 190 seconds of normal
first-logon progress, then performs bounded PowerShell Direct queries.
It automatically uses the saved MemLabs administrator credential; an explicit
`-GuestCredential` still overrides it. `-WhatIf` never loads credentials or
starts the VM. Saved/Paused VMs must first be resumed or shut down normally;
`-AllowTurnOff` does not bypass this live-probe precondition.

`Live-StateBefore.json`, `Live-Appx.json`, and `Live-StateAfter.json` record
machine/native OOBE state, scoped first-logon service states,
selected process/session/owner SIDs and FirstLogonAnim
thread wait reasons, registered package status and per-user install states,
and scoped provisioned-package identities/manifest presence.
Package-user identities use the AppX object's SID field rather than its type-name
string representation; unreadable/invalid SIDs make the evidence explicitly partial.
Package scopes include Windows App Runtime, VCLibs, XAML, OOBE, CloudExperienceHost, CBS,
Start Menu, Shell Experience Host, and Start Experiences. Bundle manifests are
checked at their bundle-specific path. No process command lines, memory dumps,
passwords, user-profile contents, or raw registration databases are collected.

Each guest query has a 60-second deadline and is never retried with alternate
credentials. PowerShell Direct authentication, transport, and timeout failures
stop further live queries and make the evidence partial; normal graceful shutdown
and offline collection then continue. A failed or unverified VM startup instead
stops further power/disk actions and reports failed/indeterminate evidence for
manual inspection.
The normal collector shutdown/mount safety rules still apply and the VM is
left Off when shutdown succeeds.
Individual package/service/process read errors are retained explicitly while
independent data can still be collected; they never become clean empty results.

This is inspection, **not repair or proof of recovery**: it does not change
AppX registration, policies, setup-completion flags, computer names, or domain
membership. Windows can naturally progress during the explicitly requested
boot/observation period. Validate the guest scopes and bounded host orchestration
with `vmbuild\tools\Test-WindowsVmFirstLogonProbe.ps1`, plus the existing collector
and startup-default regression scripts, on both PowerShell engines.
If the setup-state query fails before it can determine the client type, the
snapshot preserves its actual `ProbeFailed` diagnostics as explicit partial,
not-ready evidence. It does not relabel an unknown type as a server or relax
the deployment readiness gate.

### Optional FirstLogonAnim hang dump

While the existing VM is **Running and still displaying "Just a moment"**, run:

```powershell
.\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName ADA-W11CLIENT1 -IncludeLiveProbe -IncludeHangDump
```

`-IncludeHangDump` is explicit and cannot be combined with `-RepairOobe`.
It requires an already Running VM even when `-IncludeLiveProbe` is also present:
it never starts/resumes/restarts a stopped VM to obtain a dump. The normal
offline-only command remains usable when the VM is Off, but cannot reconstruct
the memory of a process that stopped at shutdown.

The collector captures a console image, then dumps only the unique
`System32\oobe\FirstLogonAnim.exe` process before live queries or shutdown.
PID, executable path, and process start time are checked again against the
native process handle, preventing PID reuse from selecting another process.
A separate guest writer uses the system DbgHelp API with full process memory,
handles, unloaded modules, and thread metadata. No external dump tool is
downloaded, and no Winlogon, LSASS, or whole-VM dump is taken.
Capture can briefly affect the target process; it is diagnostic work, not a
strictly passive query or a repair.

The writer is limited to 120 seconds and has its own watchdog. Only its owned
capture process may be stopped on timeout, never FirstLogonAnim. The host RPC
has a 180-second deadline with no authentication retry. An unverified outcome
leaves the VM running and aborts shutdown/mounting rather than destroying the
wait state. Known capture failures are explicit partial evidence.

Successful capture continues through the usual graceful shutdown/read-only
mount. The collector verifies the MDMP header and rejects files over 512 MiB,
then copies and checks the captured length/SHA-256 before including
`FirstLogonAnim.dmp` in the protected ZIP. The protected guest artifact remains
at `C:\ProgramData\MemLabsSetupDiagnostics-<token>\FirstLogonAnim-<pid>.dmp`;
its path is recorded for later operator cleanup. The offline mount is never
made writable to remove it. Owned writer scripts and output files are cleaned
up when the writer is confirmed stopped.

Process memory can contain sensitive data even in a lab; review/protect the
dump before sharing. Validate native-payload compilation, target restrictions,
deadline/unknown-outcome behavior, and verified offline transfer using
`vmbuild\tools\Test-WindowsVmFirstLogonDump.ps1` on both PowerShell engines.

### Building and qualifying Windows client base images

`vmbuild\baseimagestaging\New-BaseImage.ps1` requires a fresh disposable
first-boot qualification for Windows 10/11 client images after successful
offline Sysprep verification and **before** copying/promoting the golden image.
The installed OS's read-only registry metadata determines whether this check is
required; a custom WIM filename cannot bypass it.
Sysprep tags, shutdown, disk integrity, and hashes alone do not qualify OOBE.

The generalized source stays untouched. Qualification boots one independent,
hash-verified clone using the staging VM's hardware/switch and saved local
administrator credential. It allows Windows-owned setup restarts, waits an
additional six minutes plus the collector's observation window, and requires
both read-only snapshots to pass the existing unattended deployment readiness
checks. Only the passive settling interval permits normal Off/Starting/Stopping
transitions; the same VM must be Running at its end. Live collection remains
strict about the target staying Running. The measured settling duration is saved
in the qualification report. No completion flags, passwords, cache contents, rename, or domain-join
settings are changed. Failure prevents capture/promotion and preserves the
staging VM and diagnostic evidence; it does not replace the prior golden image.

`-OutputDirectory` selects a separate candidate directory instead of the
published OS cache. `-SkipHostPreparation` avoids unrelated host preparation
and maintenance refresh on an already prepared host. Use a new WIM basename
or the explicit clean-rebuild switches rather than reusing a failed deployment
disk or resuming an old customization VM.
Keep comparison `-Destination` paths short: Hyper-V configuration paths must be
below 260 characters. Overlong destinations are rejected before image copying
or VM creation rather than failing later while creating the Smart Paging store.

`-EnableFirstBootAutoLogon` is an **opt-in lab-image setting** for clients that
need a real first administrator sign-in to finish OOBE. After final Sysprep it
configures only the owned staging VM disk, reusing the existing local lab
administrator's answer-file password element without decoding or exporting it.
The first-logon command sets `AutoLogonCount=0` and `AutoAdminLogon=0`; it does not
set OOBE completion flags or bypass setup. This includes Microsoft's documented
[single-logon workaround](https://learn.microsoft.com/en-us/windows-hardware/customize/desktop/unattend/microsoft-windows-shell-setup-autologon-logoncount)
for the positive `LogonCount` off-by-one issue. Existing first-logon commands and
other answer-file settings are preserved. This option is not enabled by default,
does not apply to servers, and refuses disks outside the owned staging VM path.
Its staging marker also makes the existing host/DSC readiness gate wait until
cleanup is verified, preventing rename/domain join from racing that first-logon
command. Images without the marker retain their existing readiness behavior.
This is not a disk-format migration: existing supported Windows 10/11 VHDX
images do not need conversion or new metadata, and Windows Server remains
excluded from the client-only gate.

With this option, qualification additionally requires native OOBE completion
in both snapshots, an interactive desktop owned by the lab administrator, and
readable offline evidence that both autologon values are zero. A ready state
awaiting first logon, partial collection, or still-enabled autologon cannot
qualify this candidate. Use `-OutputDirectory` to retain it separately until a
full deployment smoke test is complete; no rolling `Latest` mapping is changed.

A qualified Windows client artifact gets a `.qualification.json` receipt with
its SHA-256, qualification time, and diagnostic archive. The copied artifact is
checked against the qualified source hash before promotion. The hash marker and
receipt are staged before replacing any existing artifact; a publication failure
rolls back the image and both metadata files together. Two ready snapshots are
required, not a continuously monitored readiness interval. A first-boot pass
is not a substitute for a full single-client deployment validation before
changing a rolling `Latest` image mapping. The receipt also records whether
bounded first-boot sign-in was enabled and its cleanup/OOBE completion verified.

The single-clone check is also available through
`Test-WindowsFirstLogonImage.ps1 -TestVariant FirstBootQualification`.
Existing SFAP and explicit-autologon comparison variants retain their defaults.
Windows Server offline Sysprep checks and the separate Linux builder are unchanged.

### Guided, disposable first-logon image comparison

Use this when investigating whether per-user SFAP credential-cache state carried
through `CopyProfile` contributes to a fresh Windows 11 first-logon stall.
This is an experiment, **not a production image fix or a readiness bypass**.

Stop deployment/test retry loops. In elevated PowerShell on the lab's Hyper-V
host, run:

```powershell
Set-Location E:\memlabs\vmbuild
.\tools\Test-WindowsFirstLogonImage.ps1 -VmName ADA-W11CLIENT1
```

No guest-console commands, manual registry changes, or manual VHDX edits are
needed. The selected existing VM is only a reference for the cached OS identity,
memory/CPU, secure boot/TPM, and existing virtual switch. Its power state,
configuration, and disks are not changed.

The tool:

1. Finds the OS-ID match in the locally cached file lists under `azureFiles`
   (or an already loaded `Common.AzureFilesPath`). If there is no unique match,
   it presents available Windows 11 images for a simple numbered selection.
   An explicit `-SourceVhdxPath` is available when the image lives elsewhere.
2. Inspects the chosen source **read-only** and rejects attached/differencing
   disks, completed/failed VM OS disks, non-Windows-11 images, missing
   `CopyProfile`, and answer files requesting a domain join. A fresh generalized
   base image is required: cold-booting an already-failed VM would confound
   this comparison.
3. Makes and hash-verifies two independent VHDX copies. Both receive matched
   offline inspection/mounting. The control keeps its SFAP state. Only the
   disposable test copy has known `cache0.bin`/`cache1.bin` files and their empty
   SFAP directories removed from its local profiles. Unexpected files, reparse
   points, or path mismatches stop the test instead of broadening deletion.
4. Creates fresh `ML-OOBE-C-*` and `ML-OOBE-T-*` VMs with new identities, runs
   them **one at a time**, and invokes the existing live/offline diagnostic
   collector automatically with saved MemLabs credentials.
5. Saves `FirstLogonComparison.zip` containing a comparison report and the two
   diagnostic ZIPs, **not** the large VHDX copies. The source hash is checked
   again before reporting completion.

The trial VMs use the reference VM's existing lab virtual switch; they are
isolated **copies**, not a separate isolated network. New adapters receive new
MAC addresses. The guided path requires one untagged adapter and does not
guess special VLAN/network settings. No MemLabs DSC, computer rename, or
domain-join phases run.

Allow twice the base VHDX file size plus 2 GiB of free space, and time for two
fresh Windows boots, image copies/hashes, and diagnostic collection. Progress
steps and operation limits are printed. The default workspace is a protected
`FirstLogonComparisons` sibling directory beside the original VM; `-Destination`
can select another local drive.

After evidence and final Off state are verified, the tool removes only its own
tagged trial VMs and disks. `-KeepTrialVMs` retains them Off for further inspection.
Unknown startup/operation outcomes or failed ownership checks stop the comparison
and preserve unverified resources at their reported paths. The original VM and
golden image are never cleanup targets. `-WhatIf` performs no credential loading,
mounting, copying, startup, or removal.

A cleaned copy becoming ready while the control reproduces the specific
FirstLogonAnim stall supports the cache hypothesis **in that trial only**.
Both ready means the original failure was not reproduced; both stalled means
cache removal alone did not resolve it. Other/unreadable/transitioning setup
states are inconclusive. Review the supplied diagnostics before adopting any
image-preparation change.

#### Explicit local-account sign-in variant

If the cache comparison reproduces the same temporary-account authentication
failure in both arms, test Windows-supported unattended sign-in using the
image's existing local lab-administrator account:

```powershell
.\tools\Test-WindowsFirstLogonImage.ps1 -VmName ADA-W11CLIENT1 -TestVariant ExplicitAutoLogon
```

The default `SfapCache` experiment is unchanged. `ExplicitAutoLogon` leaves
**CopyProfile and all SFAP caches untouched** in both arms. It changes only the
disposable test copy's existing `oobeSystem` Shell-Setup components by adding
`AutoLogon` for the local administrator whose name matches the saved lab
credential. No account password is reset.

The password XML element is reused from the same image's matching local-account
configuration, preferring the staging answer file when the cached Panther copy
has scrubbed sensitive data. It is not decoded, printed, or put in the report.
Missing/ambiguous accounts, non-administrator groups, unusable password elements,
namespace mismatches, and pre-existing oobeSystem autologon are rejected before
any answer file is changed. Only the exact owned test VHDX is writable; source
and control files remain unchanged, and both written answer files are read back.

The test requests `LogonCount=1`. Microsoft documents an off-by-one issue where
positive counts can allow one additional sign-in; this tool performs only its
single trial startup and does not add a registry-bypass first-logon command.
These settings are **temporary experiment data, not a production image change**.
If `-KeepTrialVMs` is used or a failure requires retention, keep the disposable
test copy protected: it contains administrator autologon configuration.

Readiness alone is not called a verified explicit-sign-in success. The report
also checks the effective autologon username and an interactive Explorer shell
owned by the lab account in both live snapshots. Missing confirmation is
inconclusive. Even a positive comparison supports an alternate sign-in path
only for that trial; it does not explain why Windows supplied the wrong
temporary-account credential or prove a permanent fix.

Run `vmbuild\tools\Test-WindowsFirstLogonImageComparison.ps1` on PowerShell 5.1
and 7 to validate discovery, source/copy safeguards, matched create/cleanup
contracts, sequential execution, verdicts, and real cold-start parameter binding
using synthetic files and mocked VM operations.

### Explicit OOBE-only recovery trial

Repair is **not** the normal deployment strategy. The client setup gates above
prevent rename/domain join from starting before Windows Welcome is complete.
For an already-stranded client, the collector additionally exposes an explicit
`-RepairOobe` trial. Ordinary collection remains read-only.

Run on the Hyper-V host, from the repository root in elevated PowerShell, with
deployment/test retry loops stopped:

```powershell
.\vmbuild\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName CST-W11CLIENT1 -RepairOobe
```

If the selected VM is Saved or Paused, repair does not start and no disk is
mounted unless `-AllowTurnOff` is explicitly supplied. That initial power-off
discards saved memory state; review that consequence before opting in:

```powershell
.\vmbuild\tools\Get-WindowsVmSetupDiagnostics.ps1 -VmName CST-W11CLIENT1 -RepairOobe -AllowTurnOff
```

This permission does not change the later verification reboot cycles, which
still require graceful shutdown.

Credentials are automatic: the tool reuses an already-loaded `Common.LocalAdmin`
or calls the main script's `Get-LocalAdminCredential` helper against the same
`vmbuild\cache\vmbuildadmin.txt` cache. This does not initialize storage,
maintenance, or host settings and does not download credentials. If the saved
credential is missing or empty, the tool stops before guest operations; initialize
credentials using the main script, or provide an explicit `-GuestCredential`
override. Credentials are never included in the repair report.

**A VM backup is optional and is skipped by default.** Without `-BackupPath`, the
confirmation and warning identify that a failed trial may require rebuilding
the client; the report records `BackupRequested=false` and `BackupVerified=false`.
Offline before/after evidence and restoration of temporary settings still apply.

To request a backup, add `-BackupPath 'E:\VMBackups'`. Use a location outside the
VM's configuration/disk directories with enough space for a complete export.
The tool then validates the stopped VM export, configuration/disks and
self-contained parent chains, and restricts the backup ACLs before starting the
selected VM. **The full export contains guest data and must not be shared as a
diagnostic archive.** A requested but unverified backup still blocks repair.

The trial supports the post-setup OOBE failure pattern, not arbitrary Windows
damage. It stops if PowerShell Direct cannot authenticate with the supplied
credential or cannot obtain an elevated, readable Windows-client state.
It temporarily removes only the three known lab Windows Update blocking
values when they are DWORD `1`, and enables/starts `wuauserv` if necessary.
If no known blocker exists, it refuses speculative repair. It never forces
setup-completion flags, resets ACLs, re-registers apps, renames the computer,
resets its machine password, or unjoins/rejoins the domain.

If instructed while the script waits, click **Next** on the failure page in
VMConnect so Windows can retry; no console command block needs pasting.
The default native-OOBE completion window is 15 minutes
(`-RepairTimeoutSeconds`, 60–3600 seconds). After completion, the script restores
the original policy/service configuration and verifies **two graceful reboot
cycles**, each with at least **190 seconds** of stable native/setup/name state.
It also confirms the shutdown hive state is complete. Verification never
uses forced power-off.

A successful result is `OobeRecoveredIdentityUnchanged`, not a claim that AD
identity or the whole deployment is repaired. Before/after diagnostics,
original settings, backup location, and stage outcomes are written to a
protected report ZIP; credentials and the VM export are excluded.
Repair captures additional console images after startup, after OOBE completion,
after each verified reboot, and on failure before any safe final shutdown.
`EvidenceStatus=Partial` identifies screenshot failures separately from the
recovery outcome. No screenshot failure silently turns into clean evidence.
Known failures restore settings where safe and leave the VM off when graceful
shutdown succeeds. A timed-out remote action or failed restoration is
`Indeterminate`: the VM may remain running, and the script does **not** blindly
retry, reboot, or overwrite later policy changes. Inspect
the original-settings receipt before taking further action. Retain any backup
that was requested.

Validate with `vmbuild\tools\Test-WindowsOobeRecovery.ps1`. It uses mocked
Hyper-V/guest operations and disposable files; live recovery viability must
still be confirmed on the affected host.

### Phase 2 tool replacement

When a tools bundle contains `tools\LogMachine\LogMachine.exe`, injection
force-stops running LogMachine instances from that exact guest destination and
waits up to 10 seconds for each to exit before extraction. Both ISO delivery
and direct-copy fallback use this behavior. Copies in other folders are not
stopped. Skipped tool sets and dry runs do not stop any LogMachine instances.
Reopen LogMachine after the update if needed.

Stop and extraction errors still fail injection; file permissions are not
weakened and failed replacements are not marked current. Validate with
[`Test-ToolInjectionRecovery.ps1`](vmbuild/tools/Test-ToolInjectionRecovery.ps1).

### Missing transient ISO recovery before VM startup

The download cache is an optimization, not a prerequisite for powering on a
retained VM. Phase 0 can start existing VMs before the current cache ISO is built.
A restored checkpoint can still reference an older content-addressed ISO whose
host file no longer exists; building a newer ISO does not repair that attachment.

Before starting a stopped VM, MemLabs ejects only missing `cache-<hash>.iso`,
`dsc-<hash>.iso`, and `tools-<hash>.iso` media from the configured cache-ISO
directory. Existing media, OS/SQL/ConfigMgr installers, unrelated paths, hard
disks, and already-running VMs are not changed. Inspection or ejection failures
are reported without claiming recovery or changing unverified media; normal
Hyper-V startup still determines whether the VM can run.
Normal provisioning then resolves/builds the current media and verifies the
path before mounting it; an unavailable download cache keeps the normal direct
download fallback. Historical hashes are not recreated with different contents.

Validate with `vmbuild\tools\Test-VmStartupMediaRecovery.ps1`. The regression uses
mocked Hyper-V operations and does not change any live VMs.

### Phase 2 DSC staging recovery

A healthy Hyper-V heartbeat does not guarantee that PowerShell Direct can open
a session. Phase 2 checks that DSC module inspection actually succeeded before
treating an absent archive or signature as a payload that needs copying. A broken
channel or timeout enters the existing guarded guest-readiness recovery once,
with a 10-minute window, then retries the inspection. That shared recovery waits
through ordinary reboots and requires repeated broken-channel evidence before
rebooting a guest with a healthy heartbeat; authentication errors do not trigger
this recovery.

Failed recovery, failed inspection, and incomplete inspection output stop staging
with the connection or inspection diagnostic instead of repeatedly attempting
copies to an unreachable guest. This automatic recovery is limited to Phase 2.
Resume the retained deployment with `-StartPhase 2` after updating the runner.

Validate with `vmbuild\tools\Test-DscPayloadReadiness.ps1`.

Phase 2 rechecks the shared Windows-client setup gate immediately before DSC
apply, including for retained VMs. If the in-guest guard observes setup regressing
after that check, the host waits for readiness before retrying instead of
reapplying DSC or rebooting an unfinished setup. AAD and migration exemptions
remain; the rename/domain-join guards and setup-completion criteria are unchanged.

Failed DSC metadata pushes stop before apply and return exception types, HRESULTs,
inner exceptions, and bounded LCM-state evidence to the host log. Last DSC status
includes its start date; unavailable status falls back to dated operational events,
and failed evidence reads are explicit. Clear-status recovery also logs the original
transport errors before its existing retry/reboot ladder.

During DSC monitoring, only successful, well-formed probes can advance progress,
reset stall/restart safeguards, or supply completion and memory-recovery evidence.
Failed or malformed reads retain the existing heartbeat/recovery limits and emit
bounded warning diagnostics at most once per minute; they do not count as a first
workflow status. Successful legacy text and structured RunId receipts remain
supported. Multiline status files stay one string, with trailing line endings
ignored when recognizing completion.

Validate with `vmbuild\tools\Test-WindowsClientSetupReadiness.ps1` and
`vmbuild\tools\Test-DscStartFailureDiagnostics.ps1`; monitor progress and receipt
handling are covered by `vmbuild\tools\Test-RemoteWorkflowDependency.ps1`.

### Shutdown cleanup after PowerShell Direct timeouts

A timed-out connection can remain in `Stopping` while blocked inside a Hyper-V
socket call, even after all PowerShell jobs have been removed. Disposing that
PowerShell instance synchronously waits for the connection and can hang shutdown
after the console's final dynamic-memory-restoration header.

Orphan cleanup, including worker and end-of-run `-Force` passes, leaves active
PowerShell invocations, nonterminal jobs, and busy runspaces untouched. `-Force`
only bypasses the minimum age. Deferred resources remain parked for a later safe
cleanup or process exit, and their count is logged. Terminal resources are still
reclaimed in the normal order.

The dedicated pinned-child launcher publishes the structured result, runs normal
PowerShell exit actions (including buffered-log flushing), then exits its owned
process without waiting for abandoned runspaces. The original exit code is
preserved. This does not terminate the parent test harness or any lab VM.

Validate with `vmbuild\tools\Test-OrphanRunspaceCleanup.ps1`.

### Phase 8 Primary prepopulation sources

Before dispatching Phase 8 workers, the host repairs missing Primary OS media,
baselines, and application installers enabled by `Tools[].Appinstall`. Installer
bytes in `C:\Apps\<tool name>` must match the host download cache by SHA-256.
Copies are verified under a temporary name before replacing the source, so an
interrupted update does not overwrite the previous MSI. Application sources do
not depend on `C:\tools` or share its cleanup lifecycle. Current sources are not
recopied, and old application-source versions are retained for existing content.

Application preloading requires the local MSI and its exact administrative-share
UNC file path to be visible through FileSystem, even from the CMSite drive,
before creating ConfigMgr objects. A site detected as already installed before
Phase 8 may warn and skip failed optional demo application/package population;
the same run's Phase 11 reports missing demo apps as warnings. Fresh sites remain
strict. Required OS/baseline payloads, site setup, and role configuration failures
remain fatal. An unreadable retained-site probe never enables warning-only mode.
Validate with `vmbuild\tools\Test-PrimaryPrepopulationPayload.ps1` and
`vmbuild\tools\Test-PerfloadingApplicationPackageReconciliation.ps1`.

Tool injection records verified file ownership in `C:\tools\.memlabs-tool-versions.json`.
A replacement removes obsolete files for the same tool only after its new files
match SHA-256. Locally modified files, paths shared with other tools, and
untracked files are preserved. Existing 7-Zip x64 MSIs can also be cleaned up
after their MSI product family, manufacturer, upgrade code, platform, and older
version are verified against the replacement. Unknown or invalid installers
are preserved with diagnostics. Cleanup never targets `C:\Apps`.
Validate with `vmbuild\tools\Test-ToolVersionCleanup.ps1` and
`vmbuild\tools\Test-ToolInjectionRecovery.ps1`. Host-side ownership migration
and matching-bundle skip behavior are covered by
`vmbuild\tools\Test-ToolOwnershipMigration.ps1`.

### Phase 8 retained-site prerequisites and client content

Report Builder readiness ignores advertised-only MSI registrations. Those
registrations do not expose installed-only properties and must not break
detection of an already-installed Report Builder.

Boundary reconciliation checks and adds membership by `BoundaryID`, including
when legacy boundaries share a display name. It does not delete or rename
existing boundaries. A genuine membership write failure fails the workflow.

Boundary-group additions, parent-DP fallback, and client-package coverage skip
CMG/cloud distribution points using native `IsCloud`/`ServiceType` metadata, not
DNS names or HTTPS/pull-DP settings. Existing CMG memberships are left unchanged;
these paths do not distribute, refresh, or wait for CMG content. CMG-only coverage
is explicitly not required. Unreadable on-premises provider state still fails
rather than being reported as covered. Site-control evidence of a retained
on-premises DP is preserved when the lagging provider views are empty or fail.
Package-wide source-version recovery is skipped when the hierarchy has cloud
DPs, since that recovery cannot exclude existing CMG targets; per-DP on-premises
coverage remains required.

Validate with `vmbuild\tools\Test-Phase8RerunResilience.ps1` and
`vmbuild\tools\Test-ClientPackageCoverageBounds.ps1`.

### Phase 8 ConfigMgr prerequisite reboot

New Windows VMs complete Windows' hardware-aware LA57 cleanup immediately after
OOBE, before role installation and checkpoints. An already-running Windows
instance is awaited; a merely queued maintenance task is not treated as active
work or successful completion. When cleanup has not completed, MemLabs runs the
validated Microsoft `la57setup.exe` action directly and observes its actual exit
instead of depending on maintenance scheduling. Windows retains the
hardware-support decision; MemLabs does not force-remove LA57 or change the task
definition. If the native utility reports that 5-level paging is unsupported on
the platform, MemLabs records that hardware-inapplicable result as complete
without treating it as a servicing failure. A proven CBS
servicing reboot is completed once and rechecked before preparation succeeds.
Linux, PXE-only, migration, and AAD OOBE paths are not changed.

CAS and Primary nodes check `PendingReboot` after their prerequisite installers
and before launching `ScriptWorkflow`. SiteSystem and standalone WSUS producers
use the same startup-cleanup/reboot ordering before background imports, parent
workflow waits, or their `Complete!` status. This covers remote DP/MP/SUP/RP
targets restored from older checkpoints, not only the site servers.
For restored older checkpoints, Phase 8 first completes the same Windows startup
cleanup so a delayed LA57 capability removal cannot introduce a new reboot
request after the gate has passed.
Absent/disabled tasks retain their existing policy. A current-boot completion
receipt is bound to the utility's SHA256 and an observed successful process exit;
old scheduler result `0` and stale receipts do not satisfy readiness. Native
stdout/stderr logs and the receipt are kept under `%ProgramData%\MemLabs`.
An invalid action, failed native process, unreadable state, or exhausted wait is
reported with its actual cause in the host log and Phase 1 failure message.
The six-minute overall execution window remains bounded, without killing
Windows servicing. The existing DSC LCM owns the reboot and
configuration resume; no reboot flags are deleted and a node without pending
servicing work is not rebooted by this check. This prevents setup from spending
both attempts on a `Pending system restart` prerequisite failure. The existing
partial-install/database safeguards still apply when resuming an earlier failure.
Consumer role checks remain fail-closed when a producer still reports CBS or
another reboot requirement. Reboot-specific failures identify the required
servicing restart; Phase 3 feature repair is still requested when features are
missing. Adding role configuration or waiting repeatedly does not clear a CBS
reboot requirement.

Validate with `vmbuild\tools\Test-ConfigMgrPrerequisiteReboot.ps1` and
`vmbuild\tools\Test-CmRolePhysicalReadiness.ps1`.

### Phase 8 restored-domain trust preflight

Before attempting SQL-host machine-account permissions, Phase 8 waits for the
selected DC's AD DS, Netlogon, and applicable DNS services using bounded PowerShell Direct
probes, then binds to that controller with the configured domain credential using
signed/sealed LDAP. RootDSE must identify the expected domain and controller and
report completed initial synchronization. Each directory bind/search has a
10-second timeout. Wrong scope, invalid credentials, and denied directory access
stop immediately; transient startup states retain the bounded wait.
Hyper-V `Running` or service state alone does not satisfy this check. A DC that does not
become ready stops the phase before trust repair, group changes, or setup jobs.

Secure-channel repair targets that DC and explicitly supplies the configured
domain credential rather than relying on a local/cached PSDirect logon token.
Only a domain member in the expected domain is eligible, and a repair must pass
a separate secure-channel test before Administrators membership is checked or
changed. On Windows PowerShell, `-Repair -Server` resets the password against the
selected DC but subsequently rediscovers the channel by domain alone. If that
step returns Boolean `False`, Phase 8 rebuilds the Netlogon channel explicitly
against the selected DC with `nltest /sc_reset:domain\controller` (15-second
process timeout). It then allows up to six independent trust-test samples,
five seconds apart. Native failures retain their exit code, stdout, and stderr;
exhausted verification includes `nltest /sc_query` status with the same timeout.
Failed/unknown trust cannot be hidden by an existing group membership or a
successful native command alone.
This path does not rejoin the domain, recreate accounts, or restart SQL.

Validate with `vmbuild\tools\Test-DomainControllerReadinessContract.ps1`.

### ConfigMgr AD schema completion

Phase 8 selects schema media from same-domain top-level sites even when restore
metadata marks them hidden. Tech-preview media retains priority when present.
The DC cannot report `Complete!` before its schema resource succeeds.

Schema readiness requires all 14 required ConfigMgr attributes and four classes
with their correct schema object types. A count of SMS-prefixed objects or a
success line in `ExtADSch.log` is not proof. Every extension attempt is followed
by independent directory readback; missing objects after three attempts or a
directory query failure stops DSC with the actual error. An already complete
schema remains a read-only success without waiting for installation media.

Validate with `vmbuild\tools\Test-ConfigMgrSchemaExtension.ps1`.

### SQLAO canary failure evidence

The canary preserves its first failure in `C:\staging\DSC\SqlAoCanaryFailure.json`
before attempting recovery. The snapshot records the workflow RunId, UTC times,
stage, target, nested exception types, ODBC SQLSTATE/native error numbers, and
SQL-client severity/state where available. Recovery and both table-cleanup
outcomes are recorded separately rather than replacing that original error.
At most two attempts are allowed. A single whole-canary rerun, after a 30-second
backoff, is permitted only for native SQL deadlock/lock-timeout errors 1205/1222,
with complete provider evidence, verified original ownership and replica/database
readiness, successful cleanup, and a durable failure snapshot. Unknown connection
failures, other/fatal SQL errors, failed recovery/cleanup, and truncated diagnostic
chains do not qualify. Both attempts remain in the snapshot even if the rerun
passes; the first error remains authoritative at the top level. SQL, cluster
services, and VMs are not automatically restarted.
Known fatal, permission, authentication, and query-shape SQL errors also stop
readiness polling immediately rather than being hidden by a later healthy probe.

Immediately after the canary writes and before each failover/failback, both
physical replicas must be healthy and in synchronous-commit mode, and every AG
database must be joined, online, synchronized, and healthy. The target databases
must also report failover readiness. Recovery uses the same pre-transition
checks; it never forces a failover to an unready target. Physical canary
connections inherit the listener's successfully tested ODBC driver and TLS
settings while retaining each node's own target/port. No driver is installed or
silently downgraded.

The host includes the snapshot beside the setup logs, with an explicit 4 MiB
capture limit. Error evidence retains up to eight exceptions and eight native
records per exception, with explicit truncation flags and bounded text fields.
The canary still fails closed; a generic disabled-connection
message is not automatically accepted as a harmless disconnect.

Phase 8 failures on SQLAO-backed CAS/Primary sites also collect evidence from
only the configured SQL owner and its same-domain AG peer. The read-only
collector discovers each instance's ERRORLOG from its registry startup
parameters, so capture does not require the SQL engine to be running. It retains
the current and previous logs' last 1000 lines (2048 characters per line), up to
100 SQL application and cluster system events per channel, and metadata for at
most 10 dump files. The event window normally starts 30 minutes before capture
and extends back to five minutes before the captured failure if recovery or
collection was delayed. Stale failure snapshots are rejected by workflow RunId.
Dump bodies are not exported.
Credential-bearing log entries/events are omitted, and the host applies its
known-credential redactor. Missing or inaccessible evidence is reported as
partial capture without suppressing available evidence from the other node.

Validate with `vmbuild\tools\Test-SqlAoSetupCanaryRecovery.ps1`,
`vmbuild\tools\Test-SqlServerFailureDiagnostics.ps1`, and
`vmbuild\tools\Test-CmRoleFailureDiagnostics.ps1`.

### Phase 8 deferred OSD content

Prepopulation submits safe OSD content requests early, without blocking unrelated
task-sequence, baseline, application, and collection work on a busy shared WIM.
Deferred requests are retained and reconciled before prepopulation completes.
Each shared-WIM prerequisite must have verified source/import state and
current-version installation on every relevant target DP before its companion
request is submitted. Imports remain serialized; no extra parallel imports,
WIM rebuilds, SQL restarts, or VM restarts are introduced.

The final deferred queue has one 90-minute polling budget for all pending
packages. Content that recovers after the old 45-minute per-package wait is
automatically targeted rather than forgotten. Query failures, unverified imports,
and terminal content states fail explicitly instead of consuming that budget.
Exhausted required targeting now fails Phase 8 rather than reporting completion
and leaving an untargeted package for Phase 11 to discover.

Distribution requests with native SQL deadlock/lock-timeout codes 1205/1222
receive at most three attempts, with target readback before another request.
Successful calls with delayed targeting and unknown/permission errors are not
blindly replayed. Phase 11 still independently requires installed, current-version
content. Retry does not change SQL isolation, locking, or parallelism settings;
ConfigMgr-owned database options retain their
[supported configuration](https://learn.microsoft.com/en-us/intune/configmgr/core/plan-design/configs/supported-configurations-for-sql-server).

Validate with `vmbuild\tools\Test-PerfloadingOsdContentReconciliation.ps1` and
`vmbuild\tools\Test-Phase11OsdContentState.ps1`.

### Phase 8 ConfigMgr proxy scope

ConfigMgr proxy enable/disable runs against the connected site's systems only.
A primary also manages its configured secondary sites; other primaries run their
own workflow, including in CAS hierarchies. Unrelated sites in the same deployment
are not treated as missing systems. Missing systems or failed proxy changes
inside the owned scope still fail the workflow for retry.

Retained Phase 8 runs recheck site-system registration before applying proxy
settings, even when the saved `InstallDP` step is complete. Newly configured
role-less `SiteSystem` VMs are registered for manual role installation;
already-ready roles and existing registrations are not reinstalled.

Validate with `vmbuild\tools\Test-BareSiteSystemRegistration.ps1`,
`vmbuild\tools\Test-CmProxySiteScope.ps1`, and
`vmbuild\tools\Test-CmRoleQuerySiteScope.ps1`.

## Upgrade release health and recovery

Phase 8 probes the configured SUP machines, including remote SUPs, rather than
assuming WSUS runs on the site server. Native running synchronization is preserved
even when ConfigMgr still reports an older failure. Idle failed/canceled syncs
receive bounded recovery; unreadable native health and exhausted recovery fail
the workflow instead of silently advancing. Repair hardens/restarts WsusPool on
the SUP and captures its WSUS diagnostics. Long-running healthy background syncs
remain asynchronous and are reported as pending, not as proven completion.
After a bounded final-recovery wait, Phase 8 re-probes every configured SUP. A
replacement sync that is still running is preserved as pending rather than
failing and replaying prepopulation; an idle failed replica or unreadable
post-recovery health still fails the workflow.
The final WSUS health-check helper is defined at script scope, independently of
downstream replica repair, so CAS, standalone primary, and child primary runs
can all call it. Sites without a configured SUP skip this check.
Before prepopulation, Phase 8 checks that every required WSUS helper has exactly
one script-scope definition. Missing, nested, duplicate, or unparseable definitions
fail immediately without retrying object creation. The collected full
`InstallCMLog.log` records the guest script path, SHA-256, PowerShell version,
and helper line/scope inventory, including on contract failure. Validate this
guard with `vmbuild\tools\Test-PerfloadingContract.ps1`; log transport is covered
by `vmbuild\tools\Test-CmFailureDiagnostics.ps1`.
Phase 11 fails an idle failed/canceled sync or an unreachable WSUS health check;
a populated catalog alone is not evidence that the latest sync recovered.
Local WSUS connectivity and SUP health checks use the same configured local
`AdminProxy.GetUpdateServer()` connection as Phase 8, rather than guessing
`localhost` endpoints that fail hostname validation on a healthy PKI SUP.
Native results/state are read directly from the subscription API, without the
heavyweight `GetStatus()` client/compliance aggregation. A separate scoped update
count is informational: an unavailable count warns, is never treated as zero,
and cannot mask a failed or unreadable native sync. Failed/unreachable checks and
unavailable counts trigger bounded WCM/wsyncmgr and SUP SoftwareDistribution/IIS
evidence capture, including the configured upstream SUP for downstream faults.

CM-to-WSUS subscription parity reads `SMS_UpdateCategoryInstance` through the
site's retrying provider-query helper, without requiring a CMSite PowerShell
drive. The provider query selects product/classification categories without a
Boolean subscription predicate; subscription values are type-checked and filtered
locally so unsubscribed categories are not counted. An unreadable or malformed CM inventory warns, requests diagnostics, and
leaves parity explicitly unverified; WSUS-only subscription counts are not
reported as a successful parity check. Offline SUPs retain their intentionally
empty subscription. Validate with `vmbuild\tools\Test-SupSubscriptionParity.ps1`
and `vmbuild\tools\Test-WsusSyncConvergence.ps1`.

### ConfigMgr client script policy and execution

Prepopulation reconciles the existing `MEMLABS-powershellbypass` setting and its
All Systems deployment before deploying baselines, including on reruns. Both
the Computer Agent policy and deployment are read back; an existing object alone
does not prove that either is configured. Readback accepts the dictionary returned
by `Get-CMClientSetting -Setting ComputerAgent`, and allows up to six reads, five
seconds apart, for a policy write to become visible without repeating the write.

Phase 11 checks running ConfigMgr clients on Windows VMs, including site servers.
`CcmExec` alone does not establish a full client: a valid `SMS_Client` identity
is required. When both that identity and Mobile Client registration are absent,
framework-only components skip client policy/baseline checks. Existing registration
with missing identity, denied reads, or malformed identity still warns.
It reads effective client PowerShell policy, current baseline evaluation outcomes,
and recent PowerShell events for rejected scripts in `CCM\SystemTemp`. When the
lab Bypass policy is missing, one machine-policy retrieval/evaluation request and
up to 60 seconds of polling are allowed. Group Policy is reported, never changed.
Schedule responses accept a typed numeric success code or a `ReturnValue`
property; absent or nonzero results remain explicit warnings, not assumed success.
Missing policy classes/namespaces on a verified full client participate in the
same bounded refresh/readback window instead of skipping recovery. They remain
unverified warnings if the schema never becomes readable; permission failures
are not treated as ordinary startup delay.
Non-compliance alone is not treated as an execution exception.
Cross-forest clients use their configured managing site's prepopulation policy,
not an unrelated local site's options.

These client-script checks are warning-only: missing/unreadable policy, pending
evaluation, discovery/runtime errors, and recent script rejections are visible
without failing Phase 11. A current policy value does not by itself establish
recovery from an earlier execution failure. Use
`vmbuild\tools\Get-CMBaselineDiagnostics.ps1` for full client logs and rule details;
validate the automated checks with `vmbuild\tools\Test-ClientScriptPolicy.ps1`.
The WSUS collector pulls the current `SoftwareDistribution.log` and up to two
newest rolled copies (`SoftwareDistribution.log*`), retaining at most 3,000 lines
per file. Capture diagnostics record source paths, sizes, timestamps, captured
line counts, omitted older files, and read errors, so a rolled SOAP fault is not
lost merely because it is absent from the current log.
An upstream outside the deployment config or a failed capture is reported
explicitly. Validate these paths with `vmbuild\tools\Test-WsusSyncConvergence.ps1`.
CM failure diagnostics include the properties of up to three WSUS per-update
errors, limited to 1,200 characters per sample, rather than only their type names.
A `Canceled`/`UserCanceled` outcome is not proof of a service restart: SQL or
transport failures can precede cancellation. Idle failures still fail validation;
only a running replacement or a newer successful cycle supersedes the old failure.

CA template selection includes both the deployment and existing same-domain VM
inventory. Adding a CA after a ConfigMgr build therefore still publishes
`ConfigMgrWebServerCertificate`, `ConfigMgrClientDistributionPointCertificate`,
and `ConfigMgrClientCertificate`. Domains without ConfigMgr IIS servers need
only the client template. Inventory discovery errors stop template provisioning
rather than silently selecting client-only.

Enabling ConfigMgr `UsePKI` on an existing hierarchy is a deployment operation,
not just CA provisioning. The deployment includes the existing site servers,
MP/DP/SUP/RP hosts, and identifiable domain-member clients in that hierarchy.
Existing VMs remain hidden from rebuild phases, but participate in enrollment
permissions, certificate readiness, IIS/WSUS/reporting TLS configuration, and
Phase 11 validation. An operational existing issuing CA is reused without
starting its offline root. Existing MP/DP/SUP roles are updated in place,
including the DP identity certificate, and site-control readback must confirm
HTTPS configuration before conversion succeeds. Discovery, enrollment, or
configuration failures stop the conversion rather than reporting CA setup as
ConfigMgr PKI completion.
Hidden conversion VMs and later VM-note imports resolve SQL, SQLAO peer/witness,
WSUS database, and other VM dependencies to known same-domain VM names, including
the lab prefix. This does not rename VMs or remove rebuild protection. `WID`
remains an internal-database marker; missing dependencies are not guessed.
Site-owner and parent-server phase metadata is generated for hidden VMs too.
Restoring the pre-Phase-8 checkpoint can leave these VMs without ConfigMgr even
though they already exist in Hyper-V and are selected for PKI reconciliation.
Hidden state is not installation evidence: hierarchy Primaries retain their
idempotent setup path before console upgrade, and Secondaries retain their
Primary workflow-receipt owner. Missing routing fails during generation or at
the workflow boundary instead of silently skipping setup. `ConfigHierarchy` and
the Primary setup-routing log record the selected parent and reconciliation flags.
The saved user configuration is unchanged by snapshot restoration. Deployment
configuration is generated before restore and includes inventory-derived runtime
flags, so those flags must not stand in for the restored guest's installation
state. Regression tests require identical site-owner/parent setup routes for the
same topology on a fresh deployment, an installed rerun, and a pre-Phase-8 restore;
existing/hidden phase protections intentionally remain different.
`AUTO` domain/prefix selection precedes existing-hierarchy discovery. Declared
conversion targets must match the deployed role/domain unless an explicit
existing-VM role mutation was staged. Existing SQLAO cluster/listener names and
virtual IPs come from deployed metadata, not stale template values.
Hidden SQLAO owners hydrate their peer and witness dependencies too. A missing
peer row does not prove a VM was deleted: single-node fallback requires a verified
host inventory refresh, an existing same-domain SQLAO owner, and an absent peer.
Hydration failures leave the topology unchanged. Incomplete SQLAO phase data
fails explicitly, including a missing witness; blank optional lab prefixes remain
supported.
VM-note identity and inventory cardinality are checked during planning; importing
dependency context never powers on its VM. Explicit PKI conversion is current-run
intent in both host and guest workflows, without permitting rebuild or maintenance
phases. Read-only hierarchy validation does not authorize VM startup or configuration.
Modified existing VMs use the same reference normalization. Required
SQL targets fail on missing/ambiguous results instead of silently choosing a row.
The normal build log/JSONL includes bounded naming, domain/prefix, import-identity,
and PKI-stage diagnostics (`ConfigRefs`, `ConfigSQL`, `ConfigHydration`, and
`ConfigPKI`), including the original PKI-planning stack on failure. These contain
selected metadata rather than complete configuration or credential dumps, and
are retained by the existing build-log bundle.
Existing MPs refresh their TLS state even when no new client push is required;
conversion does not reuse an old build's TLS-refresh flag, and refresh failures
are terminal rather than warning-only. The workflow reads the DNS domain directly
from deployment settings, including on Primaries without passive site servers;
missing domain metadata remains a terminal MP-discovery error.
Pre-population reuses registered CMSite drives and creates missing drives in
global scope, so a child script cannot dispose a shadow drive used by the
workflow. Before implicit MP discovery, TLS refresh explicitly reconnects and
re-enters the owning site's drive. Prior/current drive context, provider, and
each queried host/site are logged. Secondary MPs are queried through their
managing Primary; refresh and health targets stay in the owning domain.

The legacy domain-wide CM toggle is accepted only when the domain has one
existing hierarchy. With multiple hierarchies, explicitly include the selected
top-level site and enable its `cmOptions.UsePKI`; unrelated hierarchies and
forests are not converted. A child-site default cannot change its parent's
communication mode. Run the normal deployment through Phase 11; publishing
templates alone or skipping the conversion phases does not complete a retrofit.
Validate the offline fixtures with
`vmbuild\tools\Test-ConfigMgrPkiRetrofit.ps1` (PowerShell 7 host checks) and
`powershell.exe -NoProfile -File vmbuild\tools\Test-ConfigMgrPkiRetrofit.ps1 -GuestOnly`
(Windows PowerShell 5.1 guest checks).

Certificate autoenrollment is domain-wide and independent of client push.
Phase 2 creates the computer autoenrollment GPO (`AEPolicy=7`). Phase 3 applies
computer policy before the CA templates are published. After CA/template
provisioning, `Install-PKI` verifies autoenrollment for every new Windows domain
member, including clients with `pushClient=false`, using bounded computer-policy
refresh and `certutil -pulse` retries. A current client-auth certificate with a
private key and trusted chain is required before PKI setup reports success.
Workgroup/offline-root machines, domain controllers, and unrelated hidden
existing VMs are not part of this member-enrollment pass. Existing members
selected for ConfigMgr PKI conversion are verified before the HTTPS flip.
Validate with
`vmbuild\tools\Test-PkiAutoEnrollment.ps1`.

For HTTPS client push, the guest requests host certificate pre-staging and waits
for a receipt matching both the deployment RunId and request ID. The host checks
each target in its own domain, retries computer policy/autoenrollment, and verifies
a current client-auth certificate with a private key and trusted chain. Missing
or failed receipts stop client push. Phase 11 uses the same readiness probe for
all PKI-enabled Windows domain-member clients, even when push is disabled and
no agent/setup is present. A local issuing CA also requires this check without
a managing ConfigMgr site. Diagnostics include the applied autoenrollment policy
and certificate issuer details. Failed/wedged
setup collects ccmsetup/client MSI log tails (up to six files, 4,000 lines each);
historical errors on a currently running agent do not trigger redundant capture.
Enrollment command exit codes and recent autoenrollment events are diagnostic
evidence; a future policy cycle is no longer treated as successful readiness.
The receipt contains exactly one structured result per target. Per-target console
logging is emitted separately by the host monitor, so log objects cannot become
false certificate failures. Missing, malformed, or failed probe responses still
fail closed, and transport errors remain visible in the per-target diagnostics.
Successful receipts must contain Boolean success/readiness fields and complete,
unique coverage of the requested target set. Request publication and receipt
commit use the same state lock and atomic JSON writer; a replaced request cannot
overwrite a newer receipt and is reported as superseded rather than failing the
replacement workflow. Native enrollment invocation failures and unreadable event
logs remain diagnostic evidence. Chain URL retrieval is limited to ten seconds,
and a cryptographic error on one candidate does not hide another usable certificate.
The existing certificate validity/private-key/trust policy and lab revocation
behavior are unchanged. Validate with `vmbuild\tools\Test-PkiClientPrestage.ps1`
and `vmbuild\tools\Test-PkiPrestageState.ps1`.

Client push is explicitly per-VM. Account configuration never enables site-wide
automatic push, which would bypass `pushClient=false` and certificate pre-staging.
Deployment disables automatic push on each owning primary before discovery and
explicit pushes, including cross-forest workflows and reruns with existing
accounts. Failure to apply that policy stops discovery/push and reports a
deployment failure. CAS boundary setup does not modify client-push settings.
Requested clients that cannot be reached, discovered within the existing
shared budget, or explicitly pushed report failure instead of marking the stage
complete and relying on disabled automatic push.
This does not uninstall existing agents or cancel previously queued installs.
Validate with `vmbuild\tools\Test-ClientPushSiteResolution.ps1`.

Phase 11 domain-member Windows Time checks require a successful status query,
synchronized leap/stratum values, a non-local-clock source, and a valid last-sync
timestamp no older than 24 hours and no more than five minutes in the future.
Unhealthy checks capture native command output/exit codes, `W32Time` service
state/startup type, source/configuration/peers, and up to five time-service System
events from the last hour before attempting recovery. Enabled stopped services
are started without changing their startup type. One asynchronous
`w32tm /resync /rediscover /nowait` request is followed by verification, with at
most six status checks and five five-second polling delays. A successful request
alone is not proof of synchronization. Disabled services and existing time-source
configuration are preserved; unrecognized status output on a running service
warns with diagnostics rather than triggering speculative repair. Only verified
recovery reports `RECOVERED`; unresolved checks remain warnings, not deployment
failures. Validate with `vmbuild\tools\Test-Phase11TimeSync.ps1` under PowerShell 7
and Windows PowerShell 5.1.

Existing provider-error diagnostics, bounded CIM-memory reboot recovery, Primary
OSD/baseline payload repair, and physical/version-aware DP content checks remain
enabled. A Pull DP distribution deadline is not cleared by assuming summarizer
lag: later content/version checks must establish recovery. Scheduled runtime
upgrades defer while a test cycle holds the host mutation lease.
Legacy heartbeat-subnet SQLAO addresses are not migrated automatically; warnings
identify rebuild/connectivity checks rather than implying migration was tested.
Missing WinGet diagnostics name the maintenance identity and explain that App
Installer must be registered for that user, not only an interactive administrator.

Focused regression scripts under `vmbuild\tools` include
`Test-WsusSyncConvergence.ps1`, `Test-WsusReplicaRecovery.ps1`,
`Test-PkiClientPrestage.ps1`, `Test-GuestCimMemoryRecovery.ps1`,
`Test-GuestMemoryDiagnostics.ps1`, `Test-PerfloadingProviderResilience.ps1`,
`Test-PrimaryPrepopulationPayload.ps1`, `Test-OptionalSecondaryDpCoverage.ps1`,
`Test-MaintenanceScheduledTask.ps1`, and `Test-WinGetMaintenance.ps1`.
Run the upgrade fixtures again against the exact release commit: earlier
mixed-revision successes do not validate subsequent recovery changes.

## VM maintenance failure diagnostics

VMBuild Phase 10 reads each target VM's Hyper-V metadata before applying fixes.
Failed reads are retried up to three times, with two- and four-second delays.
Each attempt records its host, lookup outcome, VM ID/state when available, Notes
length, SHA-256 fingerprint, and failure category. Parsed Notes snapshots include
only allowlisted diagnostic fields (VM name, role, domain, update timestamp,
deployment state, phase/version, and operating system), with strings limited to
256 characters. Credential fields and unknown/nested values are excluded.
Lookup errors retain their original message, error ID, exception type, and
HRESULT. JSON errors do not include the Notes payload.
Successful retries are recorded, and the validated metadata is reused for fix
selection and execution rather than immediately read again.
The first failed attempt also records execution context and VMMS status, even
when a subsequent retry succeeds.

Before dispatching Phase 10 or launcher maintenance, the parent captures its host context and live
inventory. For each dispatched target, parent and worker logs compare the
requested name, configured/cached GUIDs, cache timestamp, and live Hyper-V
name/GUID/host/state. Workers also probe the GUIDs resolved by the parent,
including when the worker has no cache. These are diagnostic probes only:
they do not change which VM maintenance targets, rename VMs, or rewrite Notes.
Execution context includes runspace identity, ComputerName/CimSession defaults,
PowerShell/CIM session endpoints, and a bounded safe cache identity snapshot
with its timestamp and dirty flag. Scriptblock defaults are not evaluated.
This distinguishes a name/Notes/cache
disagreement from a parent/worker host or lookup disagreement.

After exhausted retries, the normal VMBuild logs include execution identity,
elevation, PowerShell/Hyper-V module context, VMMS status, up to 100 inventory
entries, and up to 20 recent warning/error event identifiers per Hyper-V VMMS,
Hyper-V Worker, and System Service Control Manager channel (15-minute window).
The evidence worker has a 20-second wait limit; collection failures, limits, and
timeouts are explicit in the logs. Raw Notes and event payloads are not exported.
Inventory entries also contain bounded, allowlisted Notes name/domain/role
and Notes fingerprints, so identity evidence does not depend on a successful
lookup of the requested name. Parent-resolved targets retain the fuller safe
Notes snapshot even when the subsequent name lookup fails.
Missing required Windows maintenance metadata fails the VM rather than treating
it as successfully maintained. No VM or service is restarted by this retry path.

Validate this path with `vmbuild\tools\Test-VMMaintenanceNoteDiagnostics.ps1`.

### Maintenance startup readiness

For pending fixes, maintenance starts required dependency VMs and the target
before inspecting `C:\Staging` or copying DSC content. Already-applied fixes do
not start or contact the guest. Newly started VMs have a ten-minute readiness
wait, allowing the existing PowerShell Direct recovery gate to run: three
consecutive broken-channel probes and at least three elapsed minutes with a
healthy heartbeat. The previous two-minute wait expired before that gate.
The existing recovery/reset limits are unchanged; authentication errors do not
count as broken-channel evidence.

Startup/readiness failures stop both batched and individual fixes before host
preparation, injection, execution, or applied-version stamping. A failed staging
inspection or DSC copy also stops maintenance rather than surfacing later as an
Edge preparation failure. VMs started for maintenance retain the existing shutdown
policy on success, failure, and exceptions: non-DC VMs are shut down unless
`SkipVMShutdown` is set; already-running VMs are not shut down.

Validate without changing lab VMs using
`vmbuild\tools\Test-MaintenanceStartup.ps1` and
`vmbuild\tools\Test-MaintenanceFixRobustness.ps1` under PowerShell 7 and
Windows PowerShell 5.1. The startup regression executes the shipped readiness
wait with a simulated clock and mocked Hyper-V operations.

### Maintenance evidence read failures

Result markers are trusted only when their remote read succeeds. A failed read
returns no marker and logs the original error, even if partial output contains
valid `Success: true` JSON. Unreadable marker files and malformed JSON are
reported rather than silently accepted.

Failed, missing, or empty transcript reads produce a warning instead of an
INFO-level fake transcript or no log entry. Requested failure-evidence collection
still runs when transcript retrieval fails, and collection errors are reported
separately. Genuine transcript content remains diagnostic text: caught guest
exceptions do not automatically change the fix verdict. Reads retain their
30-second execution timeout, single session attempt, and requested account.

Validate these failure and success paths without changing lab VMs using
`vmbuild\tools\Test-MaintenanceFixRobustness.ps1` under PowerShell 7 and
Windows PowerShell 5.1.

### ODBC Driver 18 maintenance

ODBC Driver 17 is preserved and does not satisfy Driver 18 compliance. Both
maintenance and DSC explicitly select Driver 18's MSI features with
`ADDLOCAL=ALL`: `REINSTALL=ALL` alone only repairs previously installed features
and can return success for an SDK-only product without installing the driver.
Success requires Driver 18 registration and its DLL, not just an MSI product
entry or version marker. Install and repair logs are kept separately; failure
diagnostics include the core feature's selected state. An MSI upgrade can
internally replace the older Driver 18 product, so exit code zero alone is not
proof that a usable driver remains.
The validated MSI is retained under
`%ProgramData%\MemLabs\Installers\ODBC18\<version>` using Windows Installer's
registered package filename. This permits repair without the source-name
mismatch between DSC and maintenance. Recovery selects missing features
without `REINSTALL`, and only reinstalls an already-local core feature.
Before upgrading, advertised, orphaned, or missing-cache older Driver 18 MSI registrations
in the same upgrade family are restored using `/i {ProductCode}` with explicit
license acceptance. Otherwise, their nested `RemoveExistingProducts` action
can fail its license check even when the new MSI received the property.
Registration recovery does not explicitly uninstall a driver, does not target
Driver 17 or newer versions, and must succeed before the upgrade is started.
If the original source or Windows Installer cache is missing, recovery obtains
the matching historical Microsoft MSI and validates its Microsoft signature,
product code, package code, and upgrade family before restoring the source and
cache through Windows Installer. Only known official release links are used;
an unavailable or unverifiable match fails before upgrade rather than triggering
destructive cleanup. Registration recovery and original-source recovery retain
separate verbose MSI logs.

Validate with `vmbuild\tools\Test-Odbc18VersionEnforcement.ps1` in Windows PowerShell.

### Maintenance retries and evidence

ODBC, console upgrade, and ConfigMgr Full Administrator fixes retain the existing
two host execution attempts, but collect evidence before retrying and wait 60
seconds between attempts. Remote execution is bounded to 30 minutes for ODBC,
60 minutes for console setup, and 10 minutes for administrator/provider work.
Batches containing these fixes use the combined execution budget; unrelated
fixes keep their existing retry policy. No recovery path automatically reboots a VM.

Every fix execution retains its transcript and structured result under
`C:\staging\Fix\history\<FixName>`, with a unique attempt ID. Explicit failed
results cannot become successful because another command leaked pipeline output.
These three fixes also save timestamped `*.diagnostics.log` JSON files alongside
the host VMBuild logs. Collection has a 60-second remote-command budget and a
512 KB transfer limit. It captures identity/elevation, active and on-disk source
versions, fix hashes, allowlisted deployment version metadata, both ODBC registry
views and DLL state, MSI product/cache identities, services/processes, ten recent
installer events, and bounded tails of up to ten relevant logs (60 lines each).
Collection failures and limits are explicit; tokens, passwords, SAS signatures,
and URL credentials are redacted.

Console maintenance takes its version from the **installed site's maintained
console payload**, not stale or missing `cmOptions.Version`. It verifies the
payload's console version and the site's required extension version. An external
site upgrade therefore does not trigger a downgrade to the old deployment target.
Phase 8 runs the same upgrader after site installation/update, before HTTP(S),
roles, boundaries, or isolated client-package workers connect using the console.
This runs on standalone Primaries, CAS sites, and child Primaries, including
reruns with completed site setup. Console-upgrade failures stop dependent work
instead of suppressing the provider's version-mismatch error; Phase 10 still
rechecks the console during maintenance.
A console newer than the live payload is preserved with a warning; exact
compatibility is not claimed. Phase 11 uses the same live-target/no-downgrade
policy. `Upgrade-Console.ps1 -CheckOnly` performs the read-only check.
The payload's site build comes from the site-published console extension metadata.
`ConsoleSetup.exe` is a bootstrapper that can retain an older baseline build;
its file version is diagnostic only, not evidence of a stale console payload.
Phase 11 reports console, extension, and source-build comparisons separately.

Console setup retries uninstall/install failures up to three times, does not
repeat a successful uninstall, and polls verification before reinstalling.
Incomplete or mismatched site/source builds stop before uninstall. Missing UI
directories can be restored instead of blocking recovery.

Full Administrator maintenance uses the configured setup administrator, checks
the exact domain-qualified `vmbuildadmin` principal, separates collection names
from security scopes, and retries provider readiness three times with 60-second
backoff. Attempt-owned PSDrives and directory-search resources are released.
ODBC diagnostics record attempted commands, exit codes, durations, payload hashes,
and expected/actual recovery identities. Existing advertised target products also
request cache restoration, not only older-product upgrades.

Validate with `vmbuild\tools\Test-MaintenanceFixRobustness.ps1`,
`vmbuild\tools\Test-ConsoleUpgradeRouting.ps1`, and
`vmbuild\tools\Test-Odbc18VersionEnforcement.ps1`.

## Management Point IIS readiness

`SMS_MP` can be an IIS virtual directory rather than a standalone web
application. Phase 8 and secondary-site setup inspect the exact
`IIS:\Sites\Default Web Site\SMS_MP` endpoint instead of relying on
`Get-WebApplication`. Phase 8 still requires the MP configuration, registry key,
running W3SVC service, and two consecutive ready observations; a missing endpoint
remains a failure. IIS probe errors are included in readiness diagnostics rather
than being silently reported as a missing endpoint.

Phase 11 accepts either IIS representation and checks the pool serving the
endpoint, using the root application's pool for a virtual directory. An IIS
query failure or unresolved pool fails validation.

Validate with
[`Test-CmRolePhysicalReadiness.ps1`](vmbuild/tools/Test-CmRolePhysicalReadiness.ps1)
and
[`Test-SecondarySiteInstallResilience.ps1`](vmbuild/tools/Test-SecondarySiteInstallResilience.ps1).

## Verified Windows feature prerequisites

Required Windows-feature installation now stops on cmdlet errors or an
unsuccessful result. A no-reboot installation is independently queried before
its completion receipt is written; reboot-pending features remain unverified.
The receipt retains the sorted feature signature on its first line and records
`MemLabsFeatureStateVerified=1` on its second line.

Older one-line receipts are not proof of installation: earlier versions could
write them after a failed `Install-WindowsFeature` call. Phase 2/3 rechecks those
receipts against actual installed state, and Phase 8 rejects them until that
verification succeeds. Already verified receipts retain the existing fast path.
Required-install and receipt-write errors remain visible failures.

When required server features are missing, installation temporarily permits
Windows Update as a feature-payload source. It snapshots and verifies the four
affected update policy values plus the Windows Update service's startup/running
state, keeps `NoAutoUpdate=1`, and does not start Update Orchestrator or request
normal Windows updates. WSUS URLs are not changed. The original policy values
(including absence) and service state are restored on success or failure.
Restoration failures are explicit errors and retain the automatic-update block.
Deployment-wide update lockdown is otherwise unchanged.

This avoids directing feature-payload requests at a SUP that is not ready yet,
or blocking those requests with deployment policies. Required-install failures
also publish the host's terminal failure status immediately: they no longer
spend the recovery budget repeatedly resuming/rebooting the same failed install.
The prerequisite snapshot records selected WSUS/repair-source policies and
update-service state alongside the original error and CBS/DISM evidence.

For an existing lab with a false completion receipt, update the DSC payload and
rerun Phase 3, not just Phase 8. Servicing/source failures such as `0x80240438`
must be resolved before role installation can proceed. Phase 3 failures now also
retain the prerequisite snapshot and bounded CBS/DISM logs beside the build log.

Validate with
[`Test-WindowsFeatureReceipts.ps1`](vmbuild/tools/Test-WindowsFeatureReceipts.ps1)
and
[`Test-WindowsFeatureUpdateAccess.ps1`](vmbuild/tools/Test-WindowsFeatureUpdateAccess.ps1).

## Windows proxy discovery consistency

Windows proxy connection blobs use version `0x46`, followed by the change
counter, flags, and proxy-string length at offsets 4, 8, and 12; the proxy starts
at offset 16. Setup, removal, interactive-logon and machine-logon writers use
this same layout, and proxy validation rejects malformed older blobs.
Machine-logon restamping preserves the configured proxy bypass list. A maximum
DWORD change counter resets to 1 instead of blocking reapplication or removal.
WinHTTP and .NET settings alone do not prove native proxy discovery is valid.

Phase 3 establishes its process proxy from the machine environment and checks
the expected scheme, host and port rather than parsing localized `netsh` output.
Later `ModuleAdd` resources establish their process proxy and explicitly pass
it to network-backed package commands. Required guest modules remain bundled
offline in the matching DSC package.

Updating source does not repair existing VM registry data or registered task
actions. On retained VMs, refresh `Enable-LogMachine` through the updated
`Fix-EnableLogMachine`, execute the refreshed logon helper to replace its proxy
tasks, then reapply Phase 2 proxy configuration before retrying Phase 3. This does
not require recreating the VMs. The restored code does not relax proxy-enforcement
ACLs or prove that a particular guest download failure had this cause.

Validate with
[`Test-WindowsProxyRegression.ps1`](vmbuild/tools/Test-WindowsProxyRegression.ps1).

## Interrupted ADK acquisition evidence

When Phase 3 fails or is gracefully cancelled, the launcher collects ADK evidence
from the selected CAS, Primary, passive site, and SMS Provider VMs. Failed or
gracefully cancelled Phases 4, 5 and 7 also collect package/proxy evidence from
their SQL/module targets, using the same node builders as deployment. Collection
runs after stopping workers and before closing PowerShell Direct sessions. It saves current DSC
and ADK setup log excerpts beside the host build log, plus an `AdkAcquisition.json`
manifest with bootstrapper versions/SHA-256 hashes, WinHTTP output, and machine
and SYSTEM-profile proxy settings. The snapshot decodes native connection blob
version, counter, flags, proxy, bypass and PAC fields; malformed data is retained
as an explicit decode failure, never replaced or repaired. It records helper
SHA-256 identity, scheduled-task state/results, and exact action-argument matches
against the current helper and machine settings, without saving task arguments
or credential-bearing argument hashes. A mismatch is byte-identity evidence,
not proof that an equivalent task definition is broken.

The Phase 3 bridge, ADK resource and `ModuleAdd` also save bounded process-context
records from inside DSC: SID/SYSTEM identity, PID/bitness, AppDomain, module hash,
configured/actual safe proxy endpoints, and external/local routing decisions.
Non-static proxy implementations are explicitly not probed, to avoid WPAD
network discovery during diagnostics. These records are routing observations,
not HTTP connectivity tests. Files predating the current phase are marked stale;
missing current-phase context makes the capture partial. Later-phase bundles
use a `PackageAcquisition.json` suffix and do not require ADK logs.
Process records are replaced atomically; a failed write preserves the previous
snapshot and emits a warning without changing the installation outcome.

Proxy credentials and signed-URL secrets are
redacted. Quoted sensitive values are withheld whole; ambiguous credential or
signed-query records are withheld rather than risking secret fragments.
The manifest marks redacted or withheld log content explicitly.
Large logs and bootstrapper hashing are bounded; installer payloads
are not copied. Missing or unreachable evidence is explicitly recorded.

Each read uses a 15-second remote timeout and one session-acquisition attempt.
New targets stop being scheduled after 60 seconds; session acquisition retains
its existing connection budget. Diagnostics never start/reboot VMs or change the
deployment result. Force-closing the launcher cannot guarantee collection.

Validate with
[`Test-AdkAcquisitionDiagnostics.ps1`](vmbuild/tools/Test-AdkAcquisitionDiagnostics.ps1).

## Automatic MP/RP failure evidence

Phase 7/8 failures automatically collect configured reporting targets and, during
Phase 8, MP targets associated with the failed site. This includes SQL-hosted RPs,
implicit Secondary MPs, and owning-site logs. Failed Phase 11 MP checks also
collect this evidence, including when the validation transport throws. Existing
Phase 11 reporting-validation snapshots and site-side log collection are reused;
an unexpected reporting transport exception has an independent capture path.
No additional failure-capture probes run for healthy checks.

Diagnostic and memory-recovery helpers use normal host/file logging rather than
returning logging objects. Capture warnings cannot turn a failed Boolean
validation result into a truthy array or pollute recovery results.

[`Get-ManagementPointDiagnostics.ps1`](vmbuild/tools/Get-ManagementPointDiagnostics.ps1)
compares the IIS provider result with selected `applicationHost.config` fields
and appcmd output, and records bindings, public certificate metadata, verified
feature receipts, and MP setup logs. Known log directories on all fixed drives
are searched, including non-C: installs. Site-side evidence includes
`sitecomp`, `mpcontrol`, and reporting-role logs. Logs up to 8 MiB are retained
in full; larger logs retain their last 6000 lines with an explicit capture mode.

JSON files are written beside the build log using the triggering VM's prefix,
the target VM, and `MPDiagnostics`, `RPDiagnostics`, or `SiteServerDiagnostics`.
`<VM>-Phase<N>-<timestamp>-RoleDiagnostics.json` records every target's capture
status and errors. Collection and file transfer have separate host-enforced
timeouts; large log bodies do not cross the PSDirect return stream. A failed
target cannot suppress other targets, baseline setup logs, or the original
validation failure. Only diagnostic staging files are created/removed in guests;
no services, configuration, or replication state are changed by collection.
Inline RP collection receives its bounded-process helper source explicitly.
It does not depend on `PSScriptRoot`, which is empty for the remotely compiled
collector, to locate sibling files.

Validate with
[`Test-CmRoleFailureDiagnostics.ps1`](vmbuild/tools/Test-CmRoleFailureDiagnostics.ps1).

## Reporting Point and SUP resource readiness

A running reporting service is not sufficient for Phase 8: its ReportServer
endpoint must also respond. When an RP/SUP host reports HTTP 503 after WSUS
out-of-memory errors, check its assigned memory and demand in the Phase 8
timeline before retrying; passing DNS, RPC, SMB, and WinRM checks does not
establish reporting-service health.

Windows PowerShell 5.1 does not read the ConfigMgr console executable's assembly
binding policy. The guest site-provider bootstrap applies that installed policy
to dependency requests originating under the console's `bin` directory. This
allows SqlClient to use the console's bundled `System.Text.Json` version without
downloading older DLLs or changing machine-wide PowerShell configuration.
Redirects honor the configured version range, culture, public-key token, and
target identity; missing or mismatched targets remain explicit failures.
Validate with
[`Test-CmConsoleAssemblyBinding.ps1`](vmbuild/tools/Test-CmConsoleAssemblyBinding.ps1).

The CSTest3 existing-VM mutation explicitly brings the CAS RP/SUP host to the
current baseline's 8 GB allocation. Both DP/MP/SUP hosts use 8 GB each, and the
file server uses 3 GB; SQL, site-server, and client allocations are unchanged.
The complete 13-VM fixture budget is 70 GB, with an additional 8 GB host reserve
included in the planner's 78 GB requirement, within the available 100 GB budget.

Older main-built VM Notes can still specify 3 GB for the RP/SUP host, and prior
reduced-memory configs may leave other VMs below their current allocations.
Changing fresh-build fixtures alone does not update those Notes, so the mutation
also includes memory-only updates for the existing RP/SUP host, added DP/MP/SUP
host, and file server. Regenerate previously materialized mutation configs to
include these changes. Phase 0 applies the resizes and restarts affected VMs;
rerunning from Phase 3 then includes PBIRS verification in Phase 7 before
ConfigMgr role setup.

Role-target diagnostics read reporting-service logs from both MemLabs' configured
PBIRS install directory and the default Program Files location, limiting each
pattern to its two newest files. Failure-log manifests explicitly convert typed
artifact lists to arrays so PowerShell's collection binder cannot discard the
baseline evidence with `Argument types do not match`.

Validate with
[`Test-ExistingVmMutationMaterializer.ps1`](vmbuild/tools/Test-ExistingVmMutationMaterializer.ps1),
[`Test-CmRolePhysicalReadiness.ps1`](vmbuild/tools/Test-CmRolePhysicalReadiness.ps1),
and [`Test-CmFailureDiagnostics.ps1`](vmbuild/tools/Test-CmFailureDiagnostics.ps1).

## ConfigMgr SQL failure diagnostics

Phase 8 SQL evidence collection also covers login/database-open errors 4060 and
18456, Service Broker failures, and site-control failures. For errors 4060 and
18456, it records current CM database state and availability-group role,
synchronization state/health, and suspension status alongside SQL ERRORLOG
evidence. These errors do not trigger CHECKDB; existing corruption-error
CHECKDB collection remains unchanged.

Before ConfigMgr setup creates `CM_<sitecode>`, Phase 8 also runs a disposable
SQL storage-engine canary. It checks `master`, `model`, and `msdb`, creates a
temporary database, populates a table, creates a clustered primary key, checks
the table and database, and removes the database. Any DDL, integrity, or cleanup
failure stops setup before it can leave a partial site database.

The five-minute Phase 8 host timeline includes bounded recent System events
from disk, storage, NTFS, WHEA, Hyper-V, volume, and resource-exhaustion
providers. A critical CAS/DC abort writes a final `critical-failure` snapshot so
events immediately preceding the failure are not lost.

For SQL Always On, Phase 8 additionally uses the Phase 5 `TESTDB` AG member to
rehearse the risky path: it creates clustered-key DDL before a controlled
failover, creates and merges substantial synchronized row sets after the
listener moves to the partner, verifies the merged table, fails back, and
removes the temporary tables. Any post-failover failure triggers a
best-effort return to the recorded original primary before each temporary table
is cleaned independently. The AG must remain connected, healthy, and
synchronized throughout. For slower hosts, replica session timeout is at least
30 seconds, AG health-check timeout is at least 60 seconds, and each preflight
transition has one shared 15-minute stabilization window instead of multiplying
that wait across sequential listener and replica checks. It emits periodic
listener and replica progress messages, then fails closed instead of launching
ConfigMgr setup against an unstable AG. Listener probes use the configured listener port,
while direct replica readiness and failover commands use each SQL VM's engine
port; these ports are intentionally independent.

Validate these paths with `vmbuild\tools\Test-CmFailureDiagnostics.ps1`,
`vmbuild\tools\Test-Phase8PrerequisiteDiagnostics.ps1`, and
`vmbuild\tools\Test-Phase8DiagnosticTelemetry.ps1`. Failover recovery fault
injection is covered by `vmbuild\tools\Test-SqlAoSetupCanaryRecovery.ps1`.

Unattended `Start-Test` and mixed-revision deployments request a verified Phase
8 rollback snapshot without prompting. ConfigMgr setup is not dispatched when
that requested domain snapshot is incomplete, and a failed Phase 8 run exposes
restore metadata so the bounded automatic retry restores the rollback point
before relaunching setup. `-NoSnapshot` remains an explicit opt-out for callers
that accept an unrecoverable partial-install failure.

Phase 8 site-install workflow state is written through a validated atomic
replacement and cross-VM readers retry transient I/O or JSON failures before
failing with the source path. Explicit guest `-Failure` reports always terminate
the owning phase script; critical site-install and role boundaries also propagate
unhandled exceptions. A CAS update that exhausts its bounded retries persists
`UpgradeSCCM=Error`, captures `cmupdate.log`, `hman.log`, and
`dmpdownloader.log` retry evidence, and stops before any primary or dependent
role can enter an impossible wait. The hierarchy readers treat `Error` as
terminal and bound dependency waits to four hours.
The CAS registration wait also checks the Primary's exact-current-RunId failure
receipt before sleeping; its registration window is capped at four hours.
The host recognizes the actual VM in `Waiting for Primary site ... (<VM>)`,
registers terminal output while the source worker is still collecting evidence,
and propagates cancellation through dependent receipt waits. Cancellation is
requested asynchronously so remoting close cannot hold the phase monitor.
The shared requester dispatches the public `Job.StopJob()` method through a CLR
delegate on the thread pool: `PSRemotingJob` does not expose `StopJobAsync`.
Pending requests retain their job objects until the stop call finishes, even if
the job state becomes terminal first. Cancellation errors are reported by the
cleanup pass, and active cancellation is never force-disposed. Real remoting-job
and blocked-stop fixtures are covered by `vmbuild\tools\Test-JobCancellation.ps1`.
Unrelated workers and the original failing worker's diagnostic capture are not
cancelled by this dependency-only path. End-of-run worker cleanup includes jobs
already in `Stopping` state.

Failure logs are copied beside the host build log as individual VM captures
finish; those files can be collected before the overall phase exits. A missing
or unreadable local `SMS\Identification` key is not proof of an installed site
even when the saved configuration contains a SiteCode. Console preflight stops
without launching setup and logs the configured code, process/OS bitness, and
selected `SMS\Setup` metadata while preserving the original exception. It does
not synthesize registry keys or silently use configured identity as live proof.

Guest script failures automatically record `Exception.ToString()` (including
inner exceptions and .NET stacks), error ID, source position, and the complete
PowerShell stack in `InstallCMLog.log`. The normal host log collector pulls this
file in full. Host status, failure receipts, and breadcrumbs put the deepest
cause first so bounded summaries do not hide an assembly-load or SQL error
behind a generic wrapper. Caller-owned retries retain warning severity until
their retry budget is exhausted.

The first-run request to force AD replication is an optimization, not an AD
readiness gate. If controller or domain discovery fails, including AD's
`A local error has occurred`, the workflow logs a warning and continues with
normal AD replication instead of aborting setup. Required provisioning errors
remain fatal.

Validate these contracts with
`vmbuild\tools\Test-GuestScriptMemoryBoundary.ps1`,
`vmbuild\tools\Test-ScriptWorkflowStateIo.ps1`, and
`vmbuild\tools\Test-CmHierarchyFailurePropagation.ps1`,
`vmbuild\tools\Test-RemoteWorkflowDependency.ps1`, and
`vmbuild\tools\Test-PhaseFailurePropagation.ps1`. Optional AD discovery is
covered by
[`Test-ScriptWorkflowAdReplication.ps1`](vmbuild/tools/Test-ScriptWorkflowAdReplication.ps1).

Critical DC/CAS aborts also finalize the phase elapsed time before returning the
failure tally, so result validation preserves the guest setup error instead of
replacing it with a malformed-tally exception.

Phase 8 projected CIM reads retry recognized out-of-memory failures three times,
including WMI `0x80041006` and the literal `Out of memory` message. Exhaustion
leaves an atomic, deployment-RunId-scoped request for the host. The host permits
one graceful reboot per affected VM per Phase 8 run, verifies PowerShell Direct,
WMI, DSC and scheduled-task readiness, then resumes the existing DSC configuration
and workflow step state without restoring a snapshot. A second request, failed
graceful reboot, readiness timeout, or resume failure fails the VM explicitly.
Other errors and stale requests never trigger this recovery.

Projected CIM reads separately retry `WBEM_E_PROVIDER_DISABLED` (`0x8004108A`)
for up to two minutes when the SMS Provider has been unloaded. The HRESULT is
recognized from the CIM error ID even when the exception message is generic,
and each retry's query timeout and delay are capped by the remaining budget.
These read-only retries neither consume the three-attempt memory retry budget
nor request a reboot. A persistent outage still fails coverage without treating
unknown provider state as missing content; coverage errors retain the CIM error
ID instead of claiming that a memory retry occurred.

Host VM startup does not enter recovery for an empty captured error collection;
the refreshed Hyper-V state determines success. Saved-state, file-lock, and
memory recovery inspect all captured startup errors. Validate offline with
[`Test-StartVM2ErrorHandling.ps1`](vmbuild/tools/Test-StartVM2ErrorHandling.ps1).

Graceful resume/DSC restarts close only idle cached PowerShell Direct sessions
for the target VM before requesting shutdown. Busy or unverifiable cached
pipelines fail closed without disposal or shutdown. A Hyper-V shutdown job still
running after the initial 180-second wait is observed, not cancelled or treated
as proof of failure. The existing 30-minute no-progress watchdog watches VM
state/heartbeat/status; an uptime reset proves a guest restart and an `Off` state
permits a normal start. In-progress or stalled shutdown never permits hard
power-off, including when `AllowTurnOff` was requested. Timeout diagnostics in
the normal VMBuild log/JSONL include VM state, heartbeat, status, uptime, shutdown
job state, and the original shutdown result; late job errors are also retained.
These signals do not prove that Windows servicing itself is making progress.
Validate with `vmbuild\tools\Test-SmartVmRestartSafety.ps1` and
`vmbuild\tools\Test-AutomatedResumePreparation.ps1`.

Before that reboot, and again if memory recovery is exhausted, the host saves
`<VM>-Phase8-<timestamp>-<trigger>-MemoryDiagnostics.json` beside the VMBuild log.
The report includes the originating workflow process snapshot and error, guest
and host memory/commit counters, largest private-memory consumers, WMI/SQL/
PowerShell processes, pagefile configuration and usage, WMI provider-host quotas,
recent resource-exhaustion/WMI memory events, and Hyper-V assigned/demanded memory.
Native counters and process enumeration remain independent of WMI. Failed sections
are recorded explicitly, guest capture is bounded to 60 seconds, and diagnostic
failures do not prevent recovery or replace the original failure. Pressure
indicators identify possible causes, not a definitive diagnosis.

Validate this path with `vmbuild\tools\Test-GuestCimMemoryRecovery.ps1` and
`vmbuild\tools\Test-GuestMemoryDiagnostics.ps1`.

Phase 11 client-package provider reads share the site's bounded three-attempt
WMI query helper. Recovered queries are identified explicitly; exhausted retries
retain namespace, class, filter, exception-chain types/HRESULTs, error identity,
and stack. Provider-job failures collect site-side logs as well as failing the
validation; they are not reported as empty or healthy package inventories.

Client-package DRS nudges share a three-attempt send helper. Deadlock, lock-wait,
and snapshot-conflict errors (1205, 1222, 3960, 3961), including wrapped SQL errors,
receive five-second backoff and a fresh connection. Every failed attempt is a
visible warning; nontransient errors stop immediately. Exhaustion still leaves
native DRS scheduling and the existing coverage gate authoritative, without
reinitializing replication or restarting services. Validate with
`vmbuild\tools\Test-DrsGroupSendRetry.ps1`.

The DRS provider's `N/A` initialization percentage is recorded as not applicable,
not as malformed data or numeric completion. The numeric 100-percent recovery
gate remains disabled until a real percentage is measured; independent link/SQL
health checks still decide readiness. Other malformed values retain their warning.
Validate with `vmbuild\tools\Test-DrsScopedReinitialization.ps1`.

Secondary-only expansions now run client-package validation through their owning
Primary, even when that unchanged Primary is absent from the partial configuration.
They also independently probe the Secondary's configured content-library PkgLib
for the production client-package metadata file, with a 30-second guest deadline.
Unreadable registry/library/session state is unverified, not proof of missing
content. A Secondary required by assigned push clients fails when physical presence
cannot be established; an unassigned Secondary remains a visible warning with
DP-side diagnostics. PkgLib presence does not itself prove version currency:
the existing provider SourceVersion and ownership checks still apply.

Validate with `vmbuild\tools\Test-Phase11ClientPackageCoverage.ps1` and
`vmbuild\tools\Test-Phase11SiteWmiRetry.ps1`.

Client-package diagnostic snapshots run in a disposable PowerShell process with
a 60-second wall-clock limit, including local provider reads and remote node
probes. A timeout terminates only that diagnostic process, records
`DiagnosticTimedOut` and the error in `ClientPackageTimeline.jsonl`, and leaves
the authoritative coverage checks and remediation running. Failed captures are
disabled until a forced deadline capture. An unreadable provider query is
classified as `ProviderStateUnreadable`, never as a missing targeting row.
Replication snapshots query the selected provider's `SMS_ReplicationLinkSummary`
directly with bounded CIM calls, rather than cold-loading the ConfigMgr module
and creating a CMSite drive inside each diagnostic worker. Missing, malformed,
or unreadable link data remains explicit partial capture; the 60-second cap is
unchanged.
Targeting records use the supported `SMS_DistributionPoint` properties; package
versions remain on the package and summarizer records, not targeting records.
The analyzer also accepts older targeting records that contain version fields.
Validate this path with `vmbuild\tools\Test-Phase8DiagnosticTelemetry.ps1`.

The coverage work itself also runs in an owned worker process. The parent reports
progress every 30 seconds even while a provider or WinRM call is blocked, stops a
worker with no checkpoint for five minutes, and enforces the worker's stage
deadlines independently of its polling loop. Existing 10-minute DP resolution,
30-minute replication-link, and 12/45-minute content budgets remain; the existing
one-time repair extension is preserved. Final-state collection is bounded to
three minutes, legacy post-deadline DP diagnostics share a 60-second budget, and
the discovery refresh has a 60-second limit. An independent two-hour ceiling
guards the entire worker. The Windows Job Object also cancels nested diagnostic
workers, including when their owning process exits unexpectedly.

Coverage deadline/stall exhaustion records `CoverageTimedOut`, retains the last
checkpoint and required DP set, and **warns rather than failing Phase 8**. Existing
CIM memory retries and distribution re-arm cadences are retained; a killed
worker is not blindly replayed, since it may have already changed distribution
state. Non-timeout script/provider errors remain failures. Live host progress is
scoped to the current workflow RunId so an older worker cannot mask current work.

Phase 11 is authoritative after that warning. Every required regular DP, and any
Secondary DP with assigned push clients, must report the current production client
package version Installed even when a fallback DP is healthy. Missing packages/rows and
unreadable boundary coverage fail validation. Unassigned Secondary DPs retain
their optional grace/fallback behavior; foreign-site DPs are not judged from a
non-authoritative provider. Projected managed DPs remain in the validation scope
even when omitted from the current VM list.

Validate these contracts with `vmbuild\tools\Test-ClientPackageCoverageBounds.ps1`,
`vmbuild\tools\Test-Phase11ClientPackageCoverage.ps1`,
`vmbuild\tools\Test-OptionalSecondaryDpCoverage.ps1`, and
`vmbuild\tools\Test-StartTestHistory.ps1`.

Validate this path with `vmbuild\tools\Test-AutomatedResumePreparation.ps1` and
`vmbuild\tools\Test-PhaseFailurePropagation.ps1`.

The `vmbuild\config\tests\CSTest5-A-CSPS-PSHA.json` test configuration uses SQL
Server 2022 for its SQLAO pair after SQL Server 2019 CU32 repeatedly raised
severity-22 internal engine errors during ConfigMgr database initialization on
the test host. The local primary-site SQL instance remains on SQL Server 2019,
so the same lab still covers both engine generations. Each SQLAO node receives
12 GB, up from 7 GB. Updating this file alone does not upgrade SQL or resize
existing deployed VMs; the SQLAO pair must be rebuilt for those changes.

On reruns, configuration conversion identifies a SQLAO secondary through the
unique SQLAO owner's `OtherNode` reference, even if older VM metadata lacks
`SQLAOOwnerVM` or still names an old owner. Only the owner emits the shared
SQLAO configuration. Ambiguous owner links and genuinely missing owner
dependencies remain validation failures; retained single-node recovery is
unchanged.

Phase 5 converges the SQLAO core cluster and listener Network Name resources in
both single-subnet and multi-subnet labs. Both use `listenerHostRecordTTL`
(default 300 seconds); the core registers only its active IP, and the listener
honors `listenerRegisterAllProvidersIP` (false by default for single-subnet labs,
true for multi-subnet labs). This updates the cluster parameters and refreshes DNS
registration rather than only repairing the DNS records. Legacy heartbeat-subnet
labs keep their existing setup path. Validate with
`vmbuild\tools\Test-SqlAoMultiSubnetConfig.ps1`.

Resuming at Phase 10 or 11 does not rerun Phase 5. When Phase 11 measures stale
cluster/listener DNS policy, the configured SQLAO owner now runs
`vmbuild\tools\Repair-SqlAoDnsPolicy.ps1` once, then repeats the complete SQLAO
validation once. Recovery verifies the configured IP topology before mutation,
restores previously-online resources (including an AG dependent on the listener),
reconciles A records and TTLs on every domain controller, and grants the CNO/VCO
write access only to their exact AD-integrated DNS nodes for secure registration.
It never changes zone permissions, removes deny ACEs, rebuilds the AG, changes
IP dependencies, or force-fails over. Registration or authoritative readback
failure remains fatal; a successful parameter write alone cannot pass validation.
All DNS/ACL reads are preflighted before mutation. A guest mutex excludes
overlapping repairs, and resource cycles require remaining work and restoration
budget. A host timeout reports unconfirmed guest cleanup and stops further
recovery/terminal diagnostics; verify cluster/listener/AG state before retrying.
Native cluster-resource lookups normalize wrapped names to strings. If recovery
fails after partial changes, initial failures are labeled pre-recovery evidence,
not replayed as current state; the recovery error remains fatal.
Run `vmbuild\tools\Test-SqlAoDnsPolicyRecovery.ps1` and
`vmbuild\tools\Test-SqlAoMultiSubnetValidation.ps1` for isolated regression checks.

All SQLAO instances use the lab policy `MAXDOP = 1`, on both the primary and
secondary replica. Phases 4 and 8 configure this through `SqlMaxDop` without dynamic
allocation or an active-node-only restriction. Site setup also reapplies and verifies
the configured and effective values through each physical node's SQL port before
canaries, including checkpoint retries and already-installed site paths, and
again after each ConfigMgr setup attempt, including hierarchy primaries. Retained
single-node SQLAO instances are reconciled without requiring an absent partner.
This is an online instance setting;
the previous `show advanced options` state is restored after changing it.
Phase 11 fails SQLAO validation if either value has drifted from 1 or cannot be
read. Standalone and other non-SQLAO SQL instances retain their existing settings.
Serial execution is a lab policy, not a guaranteed fix for SQL engine error 5243.
Validate with `vmbuild\tools\Test-SqlAoMaxDop.ps1` and
`vmbuild\tools\Test-SqlAoSetupCanaryRecovery.ps1`.

Phase 11 can rejoin a SQLAO replica only when cluster metadata explicitly reports
`NOT_JOINED` for the configured AG and physical instance, and a direct query to
the configured partner independently confirms it is the primary with matching
group and replica IDs. The guarded `JOIN` is followed by membership readback and
bounded health checks. Missing/ambiguous metadata or SQL errors fail visibly;
they never justify a speculative join. No database is dropped, restored,
reseeded, or force-failed over. Joining a replica does not prepare its secondary
databases: unverified local TESTDB membership still fails and requires review of
the existing database state before manual recovery.

AG checks are scoped to the configured group and SQL instance. A primary must
report both expected replicas joined, connected, and healthy; a secondary must
report its own joined, connected, healthy replica. Empty or incomplete results
never pass, including after a restart, and successful AG recovery does not erase
unrelated failures.
Any existing restart recovery targets the configured SQL service, including named
instances; partner SQL connections retain their configured physical port.
Endpoint cycling and service restarts skip unjoined replicas so parallel
validation cannot interrupt the partner's guarded join.
Validate without changing guests with `vmbuild\tools\Test-Phase11SqlAoRecovery.ps1`.
For the SYSTEM-identity and TFTP-reply probe corrections, see
[Phase 11 probe identity and TFTP replies](vmbuild/tools/OsdContentDiagnostics.md#phase-11-probe-identity-and-tftp-replies).
