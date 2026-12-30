# T-Shark Interface — Headless TShark GUI for Windows, Linux & macOS

Chasing an intermittent network fault often means leaving a 24/7 rolling packet capture running locally or on a remote SSH host—without filling a drive, breaking your SSH session with a traffic feedback loop, or having to memorize `tshark` ring-buffer flags and Windows `\Device\NPF_{GUID}` adapter names. **T-Shark Interface** is a dedicated **headless tshark GUI for Windows, Linux, and macOS** that lets you **run a rolling ring buffer capture with Wireshark (`tshark`)** or launch a detached **remote SSH packet capture** in a few clicks, while showing the exact generated CLI command in real time.

![T-Shark Interface showing the interface picker, one-click capture presets, and live CLI Command Studio](docs/images/tshark-interface-capture.png)

> **User Manual:** Read the full illustrated guide in [**`USER_MANUAL.pdf`**](USER_MANUAL.pdf).

---

## Download & Install

- **Recommended — All-in-One Suite Installer:** Install and auto-update T-Shark Interface alongside the rest of the Network Suite using [**Scout Launcher**](https://github.com/Tom-McGuire/Net-App-Launcher) ([**Download Scout Launcher Releases**](https://github.com/Tom-McGuire/Net-App-Launcher/releases)).
- **Standalone Downloads:** Grab the latest portable archive for Windows (`x64`), Linux (`x64`), or macOS directly from [**TShark-Interface Releases**](https://github.com/Tom-McGuire/TShark-Interface/releases).

---

## Dependencies & Capture Permissions

T-Shark Interface drives Wireshark's official `tshark` engine under the hood:

- **Windows:** Install **Wireshark (`tshark`) + Npcap** (required for local packet capture):
  ```powershell
  winget install -e --id WiresharkFoundation.Wireshark
  ```
- **Linux:** Install `tshark` via your package manager (e.g. `sudo apt install tshark`) and grant non-root capture privileges (`sudo dpkg-reconfigure wireshark-common` / `wireshark` group or `setcap cap_net_raw,cap_net_admin=eip /usr/bin/dumpcap`).
- **macOS:** Install Wireshark (`brew install --cask wireshark`) with **ChmodBPF** enabled.
- **Remote SSH Captures:** `tshark` must be installed on the target remote host (Linux/Unix or Windows OpenSSH). Local `tshark` is not required when capturing exclusively on remote SSH hosts.

### Security & Reliability Notes

- **Standard User Privileges:** Running T-Shark Interface as a standard user is recommended. Modern Npcap on Windows, `wireshark` group / `setcap` on Linux, and ChmodBPF on macOS allow non-elevated packet captures without running the GUI as Administrator/root.
- **Cloud-Leak Prevention:** By default, local captures are saved to local application data (`%LOCALAPPDATA%\TSharkCaptures` on Windows) rather than your Documents folder so sensitive PCAPNG traffic is never silently synced to OneDrive, Dropbox, or iCloud.
- **Path Sanitization & Pipe-Stall Protection:** Capture prefixes are sanitized against path traversal and NTFS alternate data streams, and all sessions run in quiet mode (`-q`) with asynchronous stdout/stderr draining to prevent pipe deadlocks under high throughput.

### Note on Windows / macOS Security Prompts

These tools are free, open-source, independent projects and are not signed with commercial certificates:

- **Windows:** If SmartScreen appears, click **"More info"** → **"Run anyway"**.
- **macOS:** Right-click the `.app` bundle, select **Open**, and confirm the prompt (or run `xattr -c TShark-Interface.app` in Terminal).

---

## Key Features

### Run a Rolling Ring Buffer Capture (Wireshark / `tshark`)
- **Multiple Capture Modes:** Switch cleanly between **Manual Stop**, **Timed Duration**, **Packet Count Limit**, and **24/7 Rolling Ring Buffer** (rotate by file size in MB or time in minutes, keeping only the latest *N* files so disks never fill up).
- **Persistent Interface Binding:** Visual interface picker (`Wi-Fi`, `Ethernet`, `NPF_Loopback`, `Tailscale`, `eth0`, `ens18`) binds to stable adapter device paths (e.g. `\Device\NPF_{GUID}`) so VPN connects or reboots never shift captures to the wrong NIC.
- **Reboot & Crash Recovery:** Detects interrupted captures after an unexpected reboot and applies your chosen policy (**Prompt to Resume**, **Auto-Restore (Unattended / Headless)**, or **Disabled**).

### Remote SSH Packet Capture & Host Manager
- **Saved SSH Hosts:** Manage Linux/Unix and Windows OpenSSH targets with one-click connection testing, OS auto-detection, and live remote `tshark` version/interface discovery (`tshark -D` over SSH).
- **Detached Background Execution:** Launches detached captures (`nohup` on Linux, hidden background process on Windows) that keep capturing even if you close the app or your SSH link drops, with automatic session re-attachment on startup (`remote_sessions.json`).
- **Anti-Feedback-Loop Presets:** One-click **Exclude SSH & RDP** preset (`not port 22 and not port 3389`) prevents remote capture sessions from capturing their own management traffic.

### One-Click Presets & Live CLI Command Studio
- **Built-In Presets:** *All Traffic*, *Exclude SSH & RDP*, *Web Traffic*, *DNS Resolution*, *DHCP & BootP*, *ICMP / Ping*, *Headers Only (96B Snaplen)*, and *24/7 Rolling Ring Buffer*.
- **Interactive BPF Filter Assistant:** Syntax helper and cheatsheet for Berkeley Packet Filters.
- **Live Command-Line Studio:** Displays the exact generated `tshark` (or `ssh ... tshark`) command live as you toggle options, with **PowerShell** (`& ` call operator) vs. **CMD / Bash** formatting and one-click copy.
- **Active Session Manager & Capture Vault:** Live PID badge, elapsed timer, dynamic file/ring-buffer size monitor, graceful `SIGINT` buffer-flush termination, and direct handoff to **Wireshark**, **Packet Scout**, or **Socket Scout**.

### Headless CLI Worker (`tshark_interface_cli`) & Suite Automation
- Ships with the pure-Dart `tshark_interface_cli` worker (integrating with `scout tshark ...` and `scout mcp`) for headless interface enumeration (`interfaces`), bounded/ring-buffer local captures (`capture`), remote SSH captures (`remote-capture`), and GUI control (`stop`, `gui status|results|shutdown`).
- Exposes `SuiteControlServer` on loopback port `44109` for automated suite orchestration and E2E pipelines.

---

## Development

### Prerequisites
- [Wireshark](https://www.wireshark.org/) (`tshark` + `Npcap` on Windows)
- [Flutter SDK](https://flutter.dev/) (3.13+ / Dart 3.13+)

### Run, Test & Build
```bash
flutter pub get
flutter analyze
flutter test

# Run the desktop GUI
flutter run -d linux   # or -d windows / -d macos

# Build the pure-Dart CLI worker
dart build cli --target=bin/tshark_interface_cli.dart -o build/cli
./build/cli/bundle/bin/tshark_interface_cli version --json
```
