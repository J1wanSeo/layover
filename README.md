<p align="center"><img src="docs/icon.png" width="128" alt="Layover icon"></p>

<h1 align="center">Layover</h1>

<p align="center">
A macOS menu bar app that sends <b>only one Chrome window</b> through your WireGuard VPN.<br>
Everything else on your Mac stays on your normal connection — or switch to <b>whole Mac</b> mode when you need it.
</p>

<p align="center"><a href="#한국어">한국어</a></p>

<p align="center">
  <img src="docs/images/menu.png" width="280" alt="Layover menu, connected to Seoul">
  &nbsp;&nbsp;
  <img src="docs/images/vpn-chrome.png" width="520" alt="VPN Chrome window showing a Seoul exit IP">
</p>

---

## Why

Most VPN apps route your whole Mac. Layover is for when you only want *some* browsing
to come out somewhere else — Korean banking from abroad, a US-only store, a streaming
site — without slowing down or relocating everything else.

- Bring your own WireGuard config — from your VPN provider's "manual configuration"
  page or your own server
- One click to connect; switch locations from the menu
- **"Open VPN Chrome"** opens a separate Chrome window (its own profile) that uses the
  tunnel. Your normal Chrome and other apps are untouched
- No root, no kernel/system extension, no Apple Developer account: WireGuard runs in
  userspace ([wireguard-go](https://git.zx2c4.com/wireguard-go) + gVisor netstack)
  and is exposed as a local SOCKS5 proxy
- DNS is resolved inside the tunnel; WebRTC is restricted so it can't leak your real IP
- **Whole Mac** mode when every app needs the tunnel (Finder file sharing, KakaoTalk, a NAS app):
  Layover turns tunnels of the official [WireGuard app](https://apps.apple.com/app/id1451685025) on and off

## Install

Requires macOS 13 or later (Apple Silicon or Intel) and Google Chrome.

### 1. Drag to Applications

Download `Layover-x.y.z.dmg` from [Releases](https://github.com/J1wanSeo/layover/releases),
open it, and drag `Layover.app` onto `Applications`. (A `.zip` is also provided.)

<img src="docs/images/install-dmg.png" width="520" alt="DMG window: drag Layover.app to Applications">

### 2. Allow it to open (first launch only)

Layover is not notarized by Apple, so macOS blocks the first launch. Click **Done**
(not *Move to Trash*).

<img src="docs/images/gatekeeper-blocked.png" width="260" alt="Layover.app Not Opened dialog">

Then open **System Settings → Privacy & Security**, scroll to **Security**, click
**Open Anyway** and confirm with your password or Touch ID. From then on it opens normally.

<img src="docs/images/open-anyway.png" width="560" alt="Privacy & Security: Open Anyway button">

If you build it yourself (see below), none of this appears.

## Usage

> The menu is in Korean for now (English labels below are translations). English UI is planned.

1. Get a WireGuard config (`.conf`) from your VPN provider. Look for "manual
   configuration", "WireGuard configuration" or "router setup". Choose platform
   *Linux* if asked; any standard `wg-quick` file works.
2. Menu bar icon → **Add config file…** → pick the `.conf` → give it a name (e.g. `seoul`).
   The file is validated and copied to `~/.config/myvpn/` (mode 600). Layover offers to
   move the original to the Trash, because it contains your private key.
3. **Connect** (연결). The menu shows the exit IP and city once the server answers.
4. **Open VPN Chrome** (VPN Chrome 열기). Only this window uses the VPN — check it at
   [ipinfo.io/json](https://ipinfo.io/json).

### Modes

Pick one under **Mode** (모드) in the menu.

| Mode | What uses the VPN | Needs |
|---|---|---|
| **Chrome only** (Chrome만) — default | The VPN Chrome window, plus apps you point at the SOCKS5 proxy | Nothing else |
| **Whole Mac** (Mac 전체) | Every app, like any system VPN | The free [WireGuard app](https://apps.apple.com/app/id1451685025) |

For **Whole Mac**, add the tunnel to the WireGuard app once: in the WireGuard app, choose
*Import tunnel(s) from file* and allow the VPN configuration when macOS asks. The menu item
**Add tunnel to WireGuard app…** opens the config folder and the app for you. After that, Layover
lists the WireGuard app's tunnels under **Location** and connects them with `scutil --nc`. It also
follows tunnels you switch on or off in the WireGuard app.

A system-wide VPN on macOS needs a Network Extension, which only a signed app can ship. The WireGuard
app is signed, so Layover uses it instead of asking for your password on every connect.

Don't run the same config in both modes at once: two clients with one key keep taking the
connection from each other. Layover turns the other mode off when you switch. Quitting Layover stops
a WireGuard tunnel only if Layover started it.

The menu bar icon shows the state:

<img src="docs/images/states.png" width="600" alt="Menu bar icons: disconnected, connecting, connected, failed">

Quitting Layover — or Layover crashing — always shuts the tunnel down.

### Command line

The app bundles the `myvpn` CLI, which works on its own:

```sh
myvpn list              # saved configs
myvpn check seoul       # validate a config without connecting
myvpn up seoul          # start tunnel + SOCKS5 on 127.0.0.1:1080 (Ctrl+C to stop)
myvpn chrome            # open the VPN Chrome window
```

Any app that supports a SOCKS5 proxy can use `127.0.0.1:1080` while the tunnel is up.

## Limitations

- **No per-app routing beyond Chrome.** It's either the VPN Chrome window (plus apps you point at the
  SOCKS5 proxy) or the whole Mac. Routing just KakaoTalk, for example, needs a Network Extension of
  Layover's own, which requires a paid Apple Developer account.
- In Chrome-only mode the window sends *everything* into the tunnel. With a split config (e.g. `AllowedIPs`
  limited to a home LAN) that window reaches only those addresses.
- Whole Mac mode reports "connected" when the WireGuard app does, which happens before the server
  has answered.
- **TCP only.** Chrome falls back from QUIC to TCP automatically.
- **WireGuard is UDP.** Networks that block UDP (some hotels and airports) can't connect;
  Layover tells you when the server never answers.
- The VPN Chrome window uses its own profile. Sign in to Chrome sync there if you want your
  bookmarks and passwords.
- After connecting, Layover asks `https://ipinfo.io` (through the tunnel) for the exit IP and city.
- The SOCKS5 proxy listens on localhost only, without authentication. Other programs on your
  Mac can use it while it's running.

## Build from source

Needs Go 1.25+ and Xcode Command Line Tools (`xcode-select --install`). Xcode itself is not required.

```sh
./scripts/build-app.sh          # → build/Layover.app (universal), Layover-<version>.dmg and .zip
swift scripts/make-icon.swift   # only to regenerate packaging/AppIcon.icns
go test ./...
```

The version comes from `packaging/Info.plist` (`CFBundleShortVersionString`).

## License

[MIT](LICENSE). Bundled third-party licenses: [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt).

Layover is not affiliated with any VPN provider. Use it with configs from services you
subscribe to, and follow their terms.

---

## 한국어

**Layover**는 macOS 메뉴바 앱으로, **Chrome 창 하나만** WireGuard VPN으로 보내요.
나머지 앱과 평소 쓰는 Chrome은 원래 인터넷 연결을 그대로 써요.

- VPN 업체의 "수동 설정(Manual configuration)" 페이지나 직접 운영하는 서버에서 받은 WireGuard `.conf`를 넣어 쓰면 돼요.
- 메뉴에서 한 번 눌러 연결하고, 위치도 메뉴에서 바꿔요.
- **VPN Chrome 열기**를 누르면 별도 프로필의 Chrome 창이 열리고, 그 창만 VPN을 타요.
- 관리자 권한이나 Apple 개발자 계정이 필요 없어요.
- Finder 파일 공유나 KakaoTalk처럼 Mac 전체가 VPN을 타야 할 때는 **Mac 전체** 모드로 바꾸면 돼요.

### 설치
1. [Releases](https://github.com/J1wanSeo/layover/releases)에서 `.dmg`를 받아 열고, `Layover.app`을 `Applications`로 끌어다 놓아요. ([그림](#1-drag-to-applications))
2. Apple 공증을 받지 않은 앱이라 처음 열면 실행이 막혀요. 경고 창에서 **완료(Done)**를 누르세요. *휴지통으로 이동*을 누르면 안 돼요.
3. **시스템 설정 → 개인정보 보호 및 보안**에서 아래 **보안** 항목까지 내려가 **그래도 열기(Open Anyway)**를 누르고 암호나 Touch ID로 확인해요. 다음부터는 그냥 열려요. ([그림](#2-allow-it-to-open-first-launch-only))

### 사용법
1. VPN 업체에서 WireGuard 설정 파일을 받아요. 플랫폼을 고르라고 하면 *Linux*를 고르세요.
2. 메뉴바 아이콘 → **설정 파일 추가…** → 이름 입력(예: `seoul`). 원본 파일에는 개인키가 들어 있어서, 휴지통으로 옮길지 물어봐요.
3. **연결**을 누르면 연결된 뒤 출구 IP와 도시가 메뉴에 표시돼요.
4. **VPN Chrome 열기**를 눌러요. 이 창만 VPN을 타요. [ipinfo.io/json](https://ipinfo.io/json)에서 확인할 수 있어요.
5. 메뉴바 아이콘으로 상태를 알 수 있어요. 착륙 모양은 꺼짐, 이륙 모양은 연결 중, 동그라미 안 비행기는 연결됨, ⚠︎는 실패예요.

### 모드
메뉴의 **모드**에서 골라요.
- **Chrome만** (기본): VPN Chrome 창만 VPN을 타요.
- **Mac 전체**: 모든 앱이 VPN을 타요. 무료 [WireGuard 앱](https://apps.apple.com/app/id1451685025)이 필요해요.
  1. WireGuard 앱에서 *파일에서 터널 가져오기*로 설정 파일을 한 번 넣어요. 메뉴의 **WireGuard 앱에 터널 추가…**를 누르면 설정 폴더와 앱을 열어줘요.
  2. 그다음부터는 Layover 메뉴의 **위치**에 WireGuard 앱의 터널이 나오고, 여기서 켜고 끌 수 있어요. WireGuard 앱에서 직접 켜고 꺼도 Layover에 반영돼요.
- 같은 설정 파일을 두 모드에서 동시에 켜면 서로 연결을 빼앗아 둘 다 끊겨요. 모드를 바꾸면 Layover가 다른 쪽을 꺼요.
- Layover를 종료하면 Layover가 켠 WireGuard 터널만 꺼요.

### 한계
- 앱별로 고를 수는 없어요. VPN Chrome 창만 타거나, Mac 전체가 타거나 둘 중 하나예요.
- Chrome만 모드에서는 그 창의 모든 접속이 터널로 가요. 집 LAN만 허용하는 설정(`AllowedIPs`)이면 그 창에서는 집 주소만 열려요.
- TCP만 지원해요. Chrome은 자동으로 TCP를 써서 문제없어요.
- WireGuard는 UDP를 써요. UDP를 막는 네트워크에서는 연결이 안 되고, 그때 메뉴에 이유가 표시돼요.
- 연결 후 출구 IP를 확인하려고 터널을 통해 ipinfo.io에 요청을 보내요.
