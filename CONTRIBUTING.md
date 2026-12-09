# Contributing

Thanks for your interest in Cortland.

## Issues

Bug reports and ideas are welcome. Use the issue forms, which ask for what
helps: your Cortland and macOS versions, and the steps to reproduce.

Security problems go through private reporting, not issues: see
[SECURITY.md](SECURITY.md).

## Pull requests

Cortland is maintained by one person, so please open an issue before writing
a change bigger than a small fix. That way we can agree on it first, and your
time isn't wasted on something that won't be merged.

Small fixes (typos, a clear bug with an obvious fix) can go straight to a pull
request.

## Building

Cortland needs macOS 13 or later and Xcode's command line tools.

```sh
swift build
./build-app.sh    # builds Cortland.app
```

Run the tests (`swift test`) from a terminal outside Cortland. Some tests
start their own `cortlandd` and use Cortland's sockets, so running them inside
a Cortland pane can reach the Cortland you're working in.

## License

By contributing, you agree that your contribution is licensed under the
project's license, [Apache 2.0](LICENSE).
