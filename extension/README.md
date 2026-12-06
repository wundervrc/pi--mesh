# pi-mesh-bridge

A Pi extension that connects your interactive Pi terminal sessions to a local `pi-mesh-daemon`, so the pi--mesh app can see and drive them. Sessions register over loopback only.

## Install

```sh
pi install npm:pi-mesh-bridge
```

Restart any running `pi` session afterwards so the extension loads.

You also need the daemon running. Start it with `pi-mesh-daemon serve`, or install it as a background service with `pi-mesh-daemon install-service`.

## Commands

### `/mesh`

Shows whether this session is connected to the local daemon and reports the loopback port it uses.

### `/mesh pair`

Generates a fresh pairing code and shows it in a modal with a URL and a link. Open the link in the pi--mesh app to attach a device to the daemon. Codes expire after 10 minutes.

`/mesh pair` needs the daemon to be running. If it is not, the command tells you how to start it.

## License

MIT. See [LICENSE](./LICENSE).

Author: wundervrc
