# Contributing to UniBuds

Thanks for helping make UniBuds work with more earbuds. Contributions of every size are welcome.

## Reporting a bug

1. Check the [open issues](https://github.com/amitdeb9/unibuds/issues) first.
2. Open a [bug report](https://github.com/amitdeb9/unibuds/issues/new/choose) and include:
   - your macOS version and UniBuds version (**Settings › About**)
   - the earbud brand and model
   - the report from **Settings › About › Copy Bluetooth Debug Info**
   - for connection problems, the log from
     `log stream --predicate 'subsystem == "com.unifiedbuds.app"'` while it happens

## Requesting a new model

Open a [model support request](https://github.com/amitdeb9/unibuds/issues/new/choose). The most useful thing you can attach is a capture of the manufacturer's phone app talking to the earbuds — for example an Android HCI snoop log (**Developer options › Enable Bluetooth HCI snoop log**) recorded while you change noise control, EQ and other settings one at a time.

## Pull requests

1. Fork the repository and create a branch from `main`.
2. Build and run locally:
   ```sh
   scripts/build-app.sh
   open build/UniBuds.noindex/UniBuds.app
   ```
3. Test with real earbuds. Note the models you tested in the pull request.
4. Keep changes focused, and match the style of the surrounding code.
5. Document any new protocol details in [PROTOCOLS.md](PROTOCOLS.md).

### Adding a brand

- Add a driver in `Sources/UniBuds/Drivers/` conforming to `EarbudDriver`.
- Detect the brand in `Brand.detect(name:)` and create the driver in `BudsManager.makeDriver`.
- Only advertise controls (`supportedANCModes`, `supportsGamingMode`, …) that actually send a command to the earbuds.

## Code of conduct

This project follows the [Code of Conduct](CODE_OF_CONDUCT.md). By taking part, you agree to uphold it.
