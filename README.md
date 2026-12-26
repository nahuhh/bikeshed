# BikeShed

An Android remote for your [BasicSwap](https://github.com/basicswap/basicswap)
node. BikeShed doesn't hold keys, run swaps, or make external connections: it
talks to the node's JSON API, and lets you control it from your pocket.

<img src="fastlane/metadata/android/en-US/images/phoneScreenshots/1.png" alt="Smart Buy screen" width="360">

## Features

- **Buy**: enter what you want, and Smart Buy (beta) plans bids across the
  offer book to fill it.
- **Swaps**: follow your bids and swaps, with filters and a full event
  timeline.
- **My Offers**: view, edit and revoke the offers you've made.
- **AMM**: create and manage the node's automated offer templates.
- **Wallets**: balances, receive addresses with QR codes, and withdrawals.
- **Notifications**: an optional background watcher for new bids, swap
  progress and wallet activity, by polling or the node's WebSocket.
- **Fiat values** from the node's price oracles.
- **App lock** with a PIN or picture.

## Requirements

- A running BasicSwap node, reachable from the phone.
- Android 7.0 (API 24) or newer, on an ARM device.

## Connecting

The easiest way: open your node's Tor page and scan the QR code under Onion
address. BikeShed connects over its built-in Tor, so the connection is
encrypted and you don't need to open any ports. Only phones you've added
on that page can connect.

Or enter the node's URL, e.g. `http://192.168.1.x:12700`, and its password
(recommended). The node's API is plain HTTP, so the password and everything
else crosses the network unencrypted. Use the app on your own network, or reach the node
through an encrypted path rather than exposing its port to the internet:

- SSH port forwarding from the phone (Termux, for instance), with the
  WebSocket port too if you use it, then connect to `http://127.0.0.1:12700`:

  ```bash
  ssh -N -L 12700:127.0.0.1:12700 -L 11700:127.0.0.1:11700 you@node
  ```
- a VPN such as WireGuard or Tailscale
- a Tor onion service, reached through the app's built-in Tor, or through
  a Tor app such as Orbot as Local Tor (`127.0.0.1:9050`) under the setup
  screen's SOCKS5 proxy
- an I2P tunnel, reached through i2pd (`127.0.0.1:4447`), or any other proxy
  as a custom `host:port`

## Building

See [BUILD.md](BUILD.md)

## License

[MIT](LICENSE)

Coin logos in `assets/coins/` belong to their respective projects and are not
covered by this license.
