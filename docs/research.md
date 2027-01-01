# Research

How the catalog was built: which sources were evaluated, how each candidate was judged, and what was rejected and why.

## Method

A candidate became an optimization only if all of these hold:

1. **Documented.** Microsoft documents the setting (Policy CSP, ADMX reference, Windows Server service guidance, VDI guidance, `powercfg` reference). Community blogs and tool configurations were used to find candidates, never as the only source.
2. **Effective.** It changes something on a supported OS. Settings that are already the default, or that newer Windows ignores, were dropped.
3. **Reversible and verifiable.** It maps to one of the six target kinds the plugin can read, write and restore (registry `REG_DWORD`/`REG_SZ`, service start type, task state, power index, active scheme, hibernation).
4. **Safe for Packer.** It can't stop WinRM or anything WinRM depends on, change networking or the firewall, or suspend the machine.
5. **Not a security trade-off.** It doesn't weaken Defender, Windows Update, auditing, logging, authentication or exploit protection.
6. **Machine-wide.** It is a computer setting, not a per-user preference that can't be verified for future users.

Each accepted candidate was then classified as `recommended`, `optional` or `high_risk` from its impact, and given the narrowest OS rules that match where Windows honors it.

## Sources

| Source | Used for |
| --- | --- |
| [Guidance on disabling system services on Windows Server with Desktop Experience](https://learn.microsoft.com/windows-server/security/windows-services/security-guidelines-for-disabling-system-services-in-windows-server) | Server service changes. Only services marked "should be disabled" are `recommended`, and only "OK to disable" services are `optional`. |
| [Optimizing Windows configuration for VDI desktops](https://learn.microsoft.com/windows-server/remote/remote-desktop-services/remote-desktop-services-vdi-optimize-configuration) | VDI candidates and their rationale |
| [Virtual Desktop Optimization Tool](https://github.com/The-Virtual-Desktop-Team/Virtual-Desktop-Optimization-Tool) | VDI candidates. Its successor, the Windows Desktop Optimization Tool, uses the same approach. VDOT matches scheduled tasks by bare name, so a task with the same name in another folder is also disabled. This plugin always uses the full task path. |
| [Citrix Optimizer (CTX224676)](https://support.citrix.com/external/article/CTX224676/citrix-optimizer-tool.html), templates of version 3.5.0.13 | VDI candidates. Its Analyze, Execute and Rollback modes inspired the dry-run, apply and rollback design. Its rollback doesn't cover app removal, which is why app removal is out of scope here. |
| Policy CSP and ADMX references on Microsoft Learn | The exact registry value, data and supported editions of each policy (linked per optimization in the [catalog](catalog.md)) |
| [Powercfg command-line options](https://learn.microsoft.com/windows-hardware/design/device-experiences/powercfg-command-line-options), [Power and performance tuning](https://learn.microsoft.com/windows-server/administration/performance-tuning/hardware/power/power-performance-tuning) | Power scheme and setting GUIDs, which were also checked against `powercfg /aliases` on a live system |

## Rejected

These frequently recommended changes were evaluated and rejected:

| Candidate | Reason |
| --- | --- |
| `NtfsDisableLastAccessUpdate` | Last-access updates have been off by default since Windows Vista, and since Windows 10 1803 and Server 2019 the value is managed by Windows itself. Overriding it gains too little to justify taking over a value Windows manages. |
| Disable the `RegIdleBackup` task | The task has done nothing since Windows 10 1803, which stopped backing up the registry. |
| Disable the `DiagTrack` service | Microsoft supports controlling diagnostic data through the `AllowTelemetry` policy, not by disabling the service. |
| Disable Windows Search (`WSearch`) | Breaks search in Outlook, Start and File Explorer. Too broad for a profile. |
| Disable Defender, SmartScreen, Windows Update, UAC, the firewall | Security controls. Protected by code. |
| Remove inbox apps and capabilities | Not reversible, and the Store can bring them back. |
| Network adapter and TCP tuning | Hypervisor- and workload-specific, and can drop the WinRM connection. |
| Paging file and memory management changes | Workload-specific. Defaults are tuned by Windows. |
| Visual effects, wallpaper, per-user Explorer settings | Per-user. They can't be verified for users that don't exist yet. |
| Diagnostic data level Security (0) | Honored only on some editions, and it breaks Windows Update for Business reports. Required (1) is used instead. |
| Disable the .NET NGEN tasks | Delays native image generation and slows application start. |
| Monitor timeout | No effect on performance in a VM. |
| `DoNotPopWACConsoleAtSMLaunch` (Windows Admin Center prompt) | Described only by community sources. |
| Hide the Server Manager welcome tile | Needs an edit of `ServerManager.exe.config`, a system file that servicing can replace. |
| Internet Explorer first-run settings | Internet Explorer is retired. No effect on current releases. |
| IE Enhanced Security Configuration, screen saver lock, password policy | Security controls. |
| Disable or deprioritize IPv6 | Network configuration, and Microsoft advises against it. |
| Crash dump, long path, remote access and branding settings | Image configuration, not optimization. |

## Remaining opportunities

Candidates that need more validation before they can be added:

- **Microsoft Edge and OneDrive update tasks**: their names and folders change between versions, so they need detection by publisher, not by path.
- **Storage Sense policy** for persistent desktops: documented, but its effect overlaps with profile management products.
- **Windows Search on session hosts** with an explicit-only, high-risk classification.
- **Measured benchmarks** per optimization (boot time, idle CPU, disk I/O) on each supported OS, to replace qualitative impact descriptions with numbers.
