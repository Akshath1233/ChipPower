# ChipPower

A lightweight (~24 MB RAM), native macOS menu bar monitor and fan controller built for **Apple Silicon**. Powered directly by `IOKit` and `AppleSMC` — zero third-party dependencies and no `sudo` required for monitoring.

<!-- Drop a screenshot in your repo and uncomment the line below -->
<!-- ![ChipPower Screenshot](assets/screenshot.png) -->

## Features

- **Ultra-Lean Menu Bar Strip:** Live **CPU %**, **RAM (% or GB)**, **GPU %**, **System Power (W)**, **Chip Temperature (°C / °F)**, and **Fan Speed (RPM)** rendered cleanly in the menu bar.
- **Traffic-Light Thermal Indicator:** Instant visual thermal status in the popover and dashboard (Green = Cool, Yellow = Warm, Red = Hot/Throttling).
- **Dedicated Dashboard Window:** Stays hidden at startup and opens on demand with three tabs — **Menu Bar**, **Fans**, and **Settings**.
- **Custom Fan Control (Macs with Fans):**
  - Live RPM monitoring out of the box (automatically hidden on fanless Macs).
  - **Auto (macOS)**, **Custom Curve** (interactive 4-point draggable graph with *Aggressive*, *Balanced*, and *Silent* presets), and **Full Blast** modes.
  - Built-in **92°C thermal safety floor** and automatic restore to macOS auto control on sleep or quit.
  - **0 MB idle RAM helper:** Optional one-click `chippower-fan` C binary that only runs for a few milliseconds when fan speed changes, then exits — no background daemon.
- **Customisable & Lightweight:** Configurable polling rate (**0.5s – 5.0s**), **°C / °F** toggle, **RAM % / GB** toggle, and native **Launch at Login** support.

## Requirements

- Mac with **Apple Silicon** (M1 or newer)
- macOS 14 (Sonoma) or newer

## Installation

1. Download **`ChipPower-v1.0.0.dmg`** from the [Releases](https://github.com/<your-username>/ChipPower/releases/latest) page.
2. Double-click the `.dmg` file and drag **`ChipPower.app`** into your **Applications** folder.
3. Launch **ChipPower** from Applications.

### First-Time Open (macOS Gatekeeper)

Because ChipPower is a free, independent build (not notarised through Apple's paid Developer Program), macOS will show a security warning on first launch:

1. Click **Done** on the popup.
2. Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to ChipPower.
3. If macOS says the app is *"damaged and can't be opened"*, open **Terminal** and run:
   ```bash
   xattr -cr /Applications/ChipPower.app
