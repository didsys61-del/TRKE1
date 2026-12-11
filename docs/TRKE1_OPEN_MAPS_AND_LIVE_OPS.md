# TRKE1 — Open maps, field tracking and communications

## Implemented in this branch

- MapLibre Flutter 0.4.1 renders the manager live map, driver/employee live map, full-screen maps, location details and route replay.
- OpenFreeMap is the no-key default style; its public service is free but is provided without an SLA. The app can use the Arabic Tareky style when a public key is supplied at build time.
- Geofence circles are rendered as geographic polygons, so their radius is represented in meters rather than screen pixels.
- Existing OSM community road reports remain visible. The backend also exposes `GET /traffic/incidents`, caches the Tareky GeoJSON incident feed for five minutes, and never exposes the Tareky secret key to the mobile app.
- Live location records now retain accuracy, speed (km/h) and heading. Existing location rows are preserved; the two telemetry columns are added as nullable columns.
- The field-account model supports both `driver` and `employee`. Both use the existing shift, GPS, road-report, chat and dispatch workflows. Location uploads remain restricted to an approved active shift.
- Chat messages now record delivery time separately from read time, and the sender sees sent, delivered and read states.

## Optional provider keys

Do not commit keys to GitHub or paste secret keys into source files.

| Key | Where to add it | Purpose |
| --- | --- | --- |
| `TAREKY_PUBLIC_KEY` (`tareky_pk_…`) | GitHub Actions secret | Selects Tareky's Arabic MapLibre style at APK build time. Without it, the app uses OpenFreeMap. |
| `TAREKY_SECRET_KEY` (`tareky_sk_…`) | Railway backend service variable | Enables the cached external incident feed at `/traffic/incidents`. |
| `ONESIGNAL_REST_API_KEY` | Railway backend service variable | Enables OneSignal push delivery for administrative broadcasts and message notifications. |

Tareky's free developer plan currently lists 50,000 units per month; map loads count as a unit while vector tiles are free. Its live traffic products are listed as not yet available, while incident feeds are available. Therefore this integration provides external incident data, not a fabricated live congestion layer. TRKE1's own congestion reports and per-device GPS speed estimates remain separate signals.

## Android build requirements

MapLibre Flutter 0.4.1 requires Android API 24 or later. The Android APK workflow sets the generated app's minimum SDK to 24, runs Flutter unit tests, checks backend JavaScript syntax, builds the release APK, and verifies its package version and signing certificate.

## Local verification

From the repository root:

```sh
node --check backend/server.js
cd mobile
flutter pub get
flutter test
flutter analyze
flutter build apk --release
```

A pull request build does not deploy the backend to Railway. Production deployment should happen only after the APK build and review pass.
