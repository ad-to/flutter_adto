# Changelog

## [1.1.1] - 2026-12-31

### Fixed

- **The iOS privacy manifest said that the advertising ID is not linked to the user.** AdTo keeps it
  with the install, so the manifest now says linked. The package reads and sends nothing new, but
  compare your App Store privacy answers: Device ID, linked to the user and used for tracking.

### Added

- Added an example showing how to use the advertising ID provider with flutter_adto.

## [1.1.0] - 2026-11-22

No changes to the package. Released with flutter_adto 1.1.0, whose version it
follows.

## [1.0.1] - 2026-11-17

No changes to the package. Released with flutter_adto 1.0.1, whose version it
follows.

## [1.0.0] - 2026-11-12

First release, for flutter_adto 1.0.0. `AdtoAdId.provider` for
`AdtoConfig.advertisingIdProvider` (the IDFA once App Tracking
Transparency is authorized, the GAID unless the user opted out),
`AdtoAdId.trackingStatus()` and `AdtoAdId.requestTracking()` for the ATT
prompt, and a privacy manifest declaring the IDFA.
