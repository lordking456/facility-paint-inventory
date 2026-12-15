# Build APK with GitHub Actions

1. Create a GitHub repository (Private is recommended).
2. Upload the **contents** of this project folder to the repository root. The `.github/workflows/build-apk.yml` file must be present at the repository root under `.github/workflows/`.
3. In Supabase, copy the Project URL and the publishable/anon key. Never use the `service_role` key in an Android app.
4. In GitHub: Settings → Secrets and variables → Actions → New repository secret. Add:
   - `SUPABASE_URL`
   - `SUPABASE_ANON_KEY`
5. Open the repository's Actions tab. Select **Build Android APK** and click **Run workflow**, or push to `main`.
6. When the workflow succeeds, open the run and download the artifact named `facility-paint-inventory-apk`.
7. Extract the artifact. It contains `app-release.apk`.

This workflow creates the Android platform folder on the GitHub runner, fetches Flutter dependencies, builds a release APK, and stores the APK as a downloadable Actions artifact for 14 days.

The generated APK is a release build but is not Play Store-signed for distribution. For wider managed deployment, configure an Android signing key and protect it as GitHub Actions secrets. Test authentication, offline sync, stock concurrency, and Excel export before operational use.
