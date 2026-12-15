# Facility Paint Inventory (Android, Offline-first)

Flutter starter project for the Facility paint stock workflow. It includes a local SQLite cache/queue, Supabase email/password sign-in, IN/OUT transaction entry, synchronization through an atomic Supabase RPC, history, and admin XLSX export.

## Important behavior

- First login and initial download require internet.
- After successful login and initial sync, cached paint data and transaction entry are available offline.
- Offline transactions are provisional (`pending_sync`). They are not confirmed central stock movements until Supabase accepts them.
- When online, `SyncService.sync()` sends queued transactions. The server locks the paint row, validates stock, and posts or rejects the transaction. Client transaction UUIDs make retries idempotent.
- Admin role is assigned in the database, never trusted from a local app setting.
- This is a starter implementation, not a production-certified inventory system. Add automated tests, secure device policy, backups, monitoring, and review the SQL/RLS before operational rollout.

## 1. Install tools (Windows)

1. Install Flutter SDK: https://docs.flutter.dev/install
2. Install Android Studio and Android SDK: https://docs.flutter.dev/platform-integration/android/setup
3. Install Git (optional but recommended).
4. In PowerShell, run `flutter doctor` and resolve Android toolchain issues.
5. Enable Developer Options and USB debugging on the Android test phone, or create an Android emulator.

## 2. Create Supabase project

1. Create a project at https://supabase.com/dashboard.
2. Open SQL Editor and run all of `supabase/schema.sql`.
3. In Authentication > Providers, enable Email.
4. Create the first user in Authentication > Users (or implement a controlled invite flow).
5. Promote the first user using the final SQL statement in `schema.sql` with the actual email.
6. Create other users in Supabase Auth. New users default to `facility` role.
7. Copy Project URL and anon/public key from Project Settings > API. Never use `service_role` in Flutter.

## 3. Generate Android platform files

From the folder containing `pubspec.yaml`:

```powershell
flutter create --platforms=android .
flutter pub get
```

The archive contains app source and SQL. `flutter create` generates the Android Gradle wrapper/platform scaffolding for your installed Flutter SDK.

## 4. Configure and run

```powershell
flutter run --dart-define=SUPABASE_URL=https://YOUR_PROJECT.supabase.co --dart-define=SUPABASE_ANON_KEY=YOUR_SUPABASE_ANON_KEY
```

Use the Supabase anon/publishable key only. RLS protects database rows. Never put a database password or service-role key in the app.

## 5. Build APK

```powershell
flutter build apk --release --dart-define=SUPABASE_URL=https://YOUR_PROJECT.supabase.co --dart-define=SUPABASE_ANON_KEY=YOUR_SUPABASE_ANON_KEY
```

APK output: `build/app/outputs/flutter-apk/app-release.apk`.

For a split APK per CPU architecture, use `flutter build apk --split-per-abi ...`. For internal distribution, sign the release build with a private upload/release keystore and keep the keystore outside source control.

## 6. First use and offline flow

1. Sign in while connected to the internet.
2. Tap the sync icon to download the paint master and transaction history.
3. Go offline and create a Stock IN or Stock OUT transaction.
4. The transaction is saved locally and marked `pending_sync`.
5. Reconnect and tap Sync. The server decides whether it can be posted.
6. If rejected for insufficient central stock, the next successful sync refreshes the authoritative stock cache.

Do not uninstall/clear app data while unsynced transactions exist. They are stored on that device.

## 7. Admin and Excel export

- Admin includes Facility features and the export button.
- To promote an account: `update public.profiles set role='admin' where email='...';`
- Export writes Stock Summary and Transaction History sheets from the local cache. Sync first for a current complete report; history synchronization is paginated in 500-row pages. Offline export includes only data already cached on that device.

## Project files

- `lib/main.dart`: initial Flutter UI, SQLite cache, sync queue, sign-in, transaction form, history, XLSX export.
- `supabase/schema.sql`: PostgreSQL tables, RLS, atomic/idempotent posting RPC, 23 initial paint records.

## Known next implementation tasks before production

- Add admin UI for managing paint records, per-item minimum stock, user roles, and stock adjustment.
- Add robust session restoration/lock policy and offline identity cache for previously authenticated users.
- Add automatic network-change sync trigger and background retry with backoff.
- Add server-side paginated export, date filters, monthly consumption report, and report audit log.
- Add conflict/rejection resolution screen and manual retry action.
- Add SQLite encryption if device storage policy requires it, plus Android backup/data retention policy.
- Add integration tests for simultaneous offline withdrawals, duplicate sync retries, and rejected transactions.
- Add app icon, package ID, release signing, and device deployment procedure.
