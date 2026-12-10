//! How many times each app was installed from the stores, for the MCP `store_installs` tool.
//!
//! - iOS: App Store Connect sales reports (first-time downloads: product types 1, 1F, 1T, F1, 1E,
//!   1EP, 1EU; updates and redownloads are left out), summed over every year since 2008. The
//!   reports cover the whole developer account, so they need its vendor number.
//! - Android: Google Play's monthly install reports in the account's Cloud Storage bucket
//!   (`stats/installs/installs_<package>_<YYYYMM>_overview.csv`), summing "Daily User Installs"
//!   (first installs per user); "Active Device Installs" of the newest day is returned as well.
//!
//! Past reports don't change, so each one is fetched once and kept in a cache file; only the
//! current month's are fetched again.
use crate::appstoreconnect::config::read_asc_config;
use crate::appstoreconnect::jwt::generate_asc_token;
use crate::workspace::types::WorkspaceProject;
use chrono::{Datelike, Duration, NaiveDate, Utc};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::Arc;

const SETTINGS_FILE: &str = "sermobileboss_store_reports.json";
const FIRST_DOWNLOADS: &[&str] = &["1", "1F", "1T", "F1", "1E", "1EP", "1EU"];
const FIRST_YEAR: i32 = 2008;
const PARALLEL: usize = 8;

/// The workspace's report settings; `vendor_number` / `play_bucket` given to the tool are saved here.
pub fn settings(ws: &str) -> Map<String, Value> {
    std::fs::read_to_string(Path::new(ws).join(SETTINGS_FILE)).ok().and_then(|c| serde_json::from_str(&c).ok()).unwrap_or_default()
}

pub fn save_settings(ws: &str, vendor_number: Option<String>, play_bucket: Option<String>) -> Result<(), String> {
    if vendor_number.is_none() && play_bucket.is_none() {
        return Ok(());
    }
    let mut s = settings(ws);
    if let Some(v) = vendor_number {
        s.insert("vendorNumber".into(), json!(v.trim()));
    }
    if let Some(b) = play_bucket {
        // Play Console copies it as gs://pubsite_prod_rev_0123/ ; the API wants the bare name.
        let b = b.trim().trim_start_matches("gs://").split('/').next().unwrap_or("").to_string();
        s.insert("playReportsBucket".into(), json!(b));
    }
    let text = serde_json::to_string_pretty(&Value::Object(s)).map_err(|e| e.to_string())?;
    std::fs::write(Path::new(ws).join(SETTINGS_FILE), text).map_err(|e| e.to_string())
}

// ── Cache of fetched reports ──────────────────────────────────────────────

fn cache_path() -> Option<PathBuf> {
    dirs::cache_dir().map(|d| d.join("com.serenaymobiledeploy.app").join("store-installs.json"))
}

type Cache = Arc<std::sync::Mutex<Map<String, Value>>>;

fn load_cache() -> Cache {
    let map = cache_path().and_then(|p| std::fs::read_to_string(p).ok()).and_then(|c| serde_json::from_str(&c).ok()).unwrap_or_default();
    Arc::new(std::sync::Mutex::new(map))
}

fn save_cache(cache: &Cache) {
    let Some(path) = cache_path() else { return };
    let _ = std::fs::create_dir_all(path.parent().unwrap());
    let _ = std::fs::write(path, Value::Object(cache.lock().unwrap().clone()).to_string());
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().timeout(std::time::Duration::from_secs(60)).build().unwrap_or_default()
}

/// Runs `jobs` at most PARALLEL at a time and returns their results in order.
async fn parallel<T, F>(jobs: Vec<F>) -> Vec<T>
where
    F: std::future::Future<Output = T> + Send + 'static,
    T: Send + 'static,
{
    let gate = Arc::new(tokio::sync::Semaphore::new(PARALLEL));
    let handles: Vec<_> = jobs
        .into_iter()
        .map(|job| {
            let gate = gate.clone();
            tokio::spawn(async move {
                let _permit = gate.acquire_owned().await;
                job.await
            })
        })
        .collect();
    let mut out = Vec::new();
    for h in handles {
        out.push(h.await.expect("report task panicked"));
    }
    out
}

// ── iOS: App Store Connect sales reports ──────────────────────────────────

#[derive(Clone, Copy, Debug)]
enum Period {
    Year(i32),
    Month(i32, u32),
    Day(NaiveDate),
}

impl Period {
    fn frequency(self) -> &'static str {
        match self {
            Period::Year(_) => "YEARLY",
            Period::Month(..) => "MONTHLY",
            Period::Day(_) => "DAILY",
        }
    }
    fn date(self) -> String {
        match self {
            Period::Year(y) => y.to_string(),
            Period::Month(y, m) => format!("{y}-{m:02}"),
            Period::Day(d) => d.format("%Y-%m-%d").to_string(),
        }
    }
    fn last_day(self) -> NaiveDate {
        match self {
            Period::Year(y) => NaiveDate::from_ymd_opt(y, 12, 31).unwrap(),
            Period::Month(y, m) => {
                let (ny, nm) = if m == 12 { (y + 1, 1) } else { (y, m + 1) };
                NaiveDate::from_ymd_opt(ny, nm, 1).unwrap() - Duration::days(1)
            }
            Period::Day(d) => d,
        }
    }
    /// The smaller reports a missing one is made of (Apple makes a year's report weeks after it ends).
    fn parts(self, yesterday: NaiveDate) -> Vec<Period> {
        match self {
            Period::Year(y) => (1..=12).map(|m| Period::Month(y, m)).filter(|p| p.first_day() <= yesterday).collect(),
            Period::Month(y, m) => {
                let first = NaiveDate::from_ymd_opt(y, m, 1).unwrap();
                // Daily reports are only kept for a year.
                (0..31).map(|i| first + Duration::days(i)).filter(|d| d.month() == m && *d <= yesterday && *d > yesterday - Duration::days(365)).map(Period::Day).collect()
            }
            Period::Day(_) => vec![],
        }
    }
    fn first_day(self) -> NaiveDate {
        match self {
            Period::Year(y) => NaiveDate::from_ymd_opt(y, 1, 1).unwrap(),
            Period::Month(y, m) => NaiveDate::from_ymd_opt(y, m, 1).unwrap(),
            Period::Day(d) => d,
        }
    }
}

enum Fetched {
    /// Apple identifier → first-time downloads.
    Units(Map<String, Value>),
    /// No report: no sales in that period, or not made yet.
    Missing,
}

async fn sales_report(token: &str, vendor: &str, period: Period) -> Result<Fetched, String> {
    let url = format!(
        "https://api.appstoreconnect.apple.com/v1/salesReports?filter[frequency]={}&filter[reportDate]={}&filter[reportSubType]=SUMMARY&filter[reportType]=SALES&filter[vendorNumber]={vendor}&filter[version]=1_0",
        period.frequency(),
        period.date()
    );
    let res = http().get(&url).bearer_auth(token).header("Accept", "application/a-gzip").send().await.map_err(|e| e.to_string())?;
    let status = res.status().as_u16();
    let bytes = res.bytes().await.map_err(|e| e.to_string())?;
    if status == 404 {
        return Ok(Fetched::Missing);
    }
    if !(200..300).contains(&status) {
        let body: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        let detail = body.pointer("/errors/0/detail").and_then(Value::as_str).unwrap_or("").to_string();
        let hint = if status == 403 { " The App Store Connect API key needs the Sales and Reports (or Finance / Admin) role." } else { "" };
        return Err(format!("App Store Connect sales report {} {}: HTTP {status} {detail}{hint}", period.frequency(), period.date()));
    }
    let mut text = String::new();
    use std::io::Read;
    flate2::read::GzDecoder::new(&bytes[..]).read_to_string(&mut text).map_err(|e| format!("Sales report {}: {e}", period.date()))?;
    Ok(Fetched::Units(parse_sales(&text)))
}

fn parse_sales(tsv: &str) -> Map<String, Value> {
    let mut lines = tsv.lines();
    let header: Vec<&str> = lines.next().unwrap_or("").split('\t').map(str::trim).collect();
    let col = |name: &str| header.iter().position(|h| h.eq_ignore_ascii_case(name));
    let (Some(id), Some(kind), Some(units)) = (col("Apple Identifier"), col("Product Type Identifier"), col("Units")) else { return Map::new() };
    let mut sums: BTreeMap<String, i64> = BTreeMap::new();
    for line in lines {
        let f: Vec<&str> = line.split('\t').collect();
        let (Some(i), Some(k), Some(u)) = (f.get(id), f.get(kind), f.get(units)) else { continue };
        if FIRST_DOWNLOADS.contains(&k.trim()) {
            *sums.entry(i.trim().to_string()).or_default() += u.trim().parse::<f64>().unwrap_or(0.0) as i64;
        }
    }
    sums.into_iter().map(|(k, v)| (k, json!(v))).collect()
}

/// First-time downloads per Apple identifier, every year until yesterday.
async fn ios_totals(ws: &str, vendor: &str, cache: &Cache) -> Result<HashMap<String, i64>, String> {
    let config = read_asc_config(ws).ok_or("App Store Connect API key is not set for this workspace (asc_status).")?;
    let token = Arc::new(generate_asc_token(&config)?);
    let today = Utc::now().date_naive();
    let yesterday = today - Duration::days(1);
    let mut todo: Vec<Period> = (FIRST_YEAR..today.year()).map(Period::Year).collect();
    todo.extend(Period::Year(today.year()).parts(yesterday));
    // The current month: Apple only has its days.
    if let Some(Period::Month(y, m)) = todo.last().copied() {
        if y == today.year() && m == today.month() {
            todo.pop();
            todo.extend(Period::Month(y, m).parts(yesterday));
        }
    }

    let mut totals: HashMap<String, i64> = HashMap::new();
    while !todo.is_empty() {
        let mut next = Vec::new();
        let mut jobs = Vec::new();
        for period in todo {
            let key = format!("ios:{vendor}:{}:{}", period.frequency(), period.date());
            if let Some(Value::Object(units)) = cache.lock().unwrap().get(&key) {
                add(&mut totals, units);
                continue;
            }
            let (token, vendor) = (token.clone(), vendor.to_string());
            jobs.push(async move { (period, key, sales_report(&token, &vendor, period).await) });
        }
        for (period, key, result) in parallel(jobs).await {
            match result? {
                Fetched::Units(units) => {
                    add(&mut totals, &units);
                    cache.lock().unwrap().insert(key, Value::Object(units));
                }
                // Long over: there were no sales. Recent: maybe not made yet, so try its parts.
                Fetched::Missing if period.last_day() < today - Duration::days(60) => {
                    cache.lock().unwrap().insert(key, json!({}));
                }
                Fetched::Missing => next.extend(period.parts(yesterday)),
            }
        }
        todo = next;
    }
    Ok(totals)
}

fn add(totals: &mut HashMap<String, i64>, units: &Map<String, Value>) {
    for (id, n) in units {
        *totals.entry(id.clone()).or_default() += n.as_i64().unwrap_or(0);
    }
}

/// bundle id → Apple identifier of the apps the API key sees.
async fn apple_ids(ws: &str) -> Result<HashMap<String, String>, String> {
    let config = read_asc_config(ws).ok_or("App Store Connect API key is not set for this workspace (asc_status).")?;
    let apps = crate::appstoreconnect::client::list_apps(&config).await.map_err(|e| e.message)?;
    Ok(apps
        .iter()
        .filter_map(|a| Some((a.pointer("/attributes/bundleId")?.as_str()?.to_string(), a.get("id")?.as_str()?.to_string())))
        .collect())
}

// ── Android: Google Play install reports in Cloud Storage ─────────────────

fn play_key(ws: &str) -> Option<PathBuf> {
    let android = Path::new(ws).join("android");
    let api = std::fs::read_dir(&android).ok()?.flatten().map(|e| e.path()).find(|p| {
        let name = p.file_name().and_then(|n| n.to_str()).unwrap_or("");
        name.starts_with("api-") && name.ends_with(".json")
    });
    api.or_else(|| [android.join("fastlane").join(crate::setup::PLAY_KEY_FILE), Path::new(ws).join("fastlane").join(crate::setup::PLAY_KEY_FILE)].into_iter().find(|p| p.exists()))
}

/// An OAuth token for the service account, read-only on Cloud Storage.
async fn google_token(key_file: &Path) -> Result<String, String> {
    #[derive(serde::Serialize)]
    struct Claims<'a> {
        iss: &'a str,
        scope: &'a str,
        aud: &'a str,
        iat: i64,
        exp: i64,
    }
    let key: Value = serde_json::from_str(&std::fs::read_to_string(key_file).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    let email = key["client_email"].as_str().ok_or("The Google Play key has no client_email")?;
    let pem = key["private_key"].as_str().ok_or("The Google Play key has no private_key")?;
    let token_uri = key["token_uri"].as_str().unwrap_or("https://oauth2.googleapis.com/token");
    let now = Utc::now().timestamp();
    let claims = Claims { iss: email, scope: "https://www.googleapis.com/auth/devstorage.read_only", aud: token_uri, iat: now, exp: now + 3600 };
    let encoding = jsonwebtoken::EncodingKey::from_rsa_pem(pem.as_bytes()).map_err(|e| e.to_string())?;
    let assertion = jsonwebtoken::encode(&jsonwebtoken::Header::new(jsonwebtoken::Algorithm::RS256), &claims, &encoding).map_err(|e| e.to_string())?;
    let body = format!("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion={assertion}");
    let res = http().post(token_uri).header("Content-Type", "application/x-www-form-urlencoded").body(body).send().await.map_err(|e| e.to_string())?;
    let data: Value = res.json().await.map_err(|e| e.to_string())?;
    data["access_token"].as_str().map(str::to_string).ok_or(format!("Google sign-in failed: {data}"))
}

fn enc(s: &str) -> String {
    s.bytes()
        .map(|b| match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => (b as char).to_string(),
            _ => format!("%{b:02X}"),
        })
        .collect()
}

async fn gcs_get(token: &str, url: &str) -> Result<reqwest::Response, String> {
    let res = http().get(url).bearer_auth(token).send().await.map_err(|e| e.to_string())?;
    match res.status().as_u16() {
        200..=299 => Ok(res),
        s @ (401 | 403) => Err(format!(
            "Google Cloud Storage refused the Play reports bucket (HTTP {s}). In Play Console, Users and permissions, give the service account \"View app information and download bulk reports\"; changes can take up to a day."
        )),
        404 => Err("The Play reports bucket doesn't exist; check play_bucket (Play Console > Download reports > Statistics > Copy Cloud Storage URI).".to_string()),
        s => Err(format!("Google Cloud Storage: HTTP {s} {}", res.text().await.unwrap_or_default())),
    }
}

/// `(name, updated)` of a package's monthly overview reports.
async fn install_reports(token: &str, bucket: &str, package: &str) -> Result<Vec<(String, String)>, String> {
    let mut found = Vec::new();
    let mut page: Option<String> = None;
    loop {
        let mut url = format!(
            "https://storage.googleapis.com/storage/v1/b/{bucket}/o?prefix={}&fields=items(name,updated),nextPageToken",
            enc(&format!("stats/installs/installs_{package}_"))
        );
        if let Some(p) = &page {
            url += &format!("&pageToken={}", enc(p));
        }
        let data: Value = gcs_get(token, &url).await?.json().await.map_err(|e| e.to_string())?;
        for item in data["items"].as_array().into_iter().flatten() {
            let name = item["name"].as_str().unwrap_or("");
            if name.ends_with("_overview.csv") {
                found.push((name.to_string(), item["updated"].as_str().unwrap_or("").to_string()));
            }
        }
        match data["nextPageToken"].as_str() {
            Some(p) => page = Some(p.to_string()),
            None => break,
        }
    }
    found.sort();
    Ok(found)
}

/// Play's CSVs are UTF-16LE with a BOM (some older ones UTF-8).
fn decode(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xFF, 0xFE]) {
        let units: Vec<u16> = bytes[2..].chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(bytes).trim_start_matches('\u{feff}').to_string()
    }
}

/// `{"installs": sum of daily first installs, "active": active devices on the last day, "date": that day}`.
fn parse_installs(csv: &str) -> Value {
    let mut lines = csv.lines().filter(|l| !l.trim().is_empty());
    let header: Vec<String> = lines.next().unwrap_or("").split(',').map(|h| h.trim().trim_matches('"').to_string()).collect();
    let col = |name: &str| header.iter().position(|h| h.eq_ignore_ascii_case(name));
    let installs = col("Daily User Installs").or(col("Daily Device Installs"));
    let (active, date) = (col("Active Device Installs").or(col("Current Device Installs")), col("Date"));
    let (mut sum, mut last) = (0i64, (String::new(), Value::Null));
    for line in lines {
        let f: Vec<&str> = line.split(',').map(|v| v.trim().trim_matches('"')).collect();
        let num = |c: Option<usize>| c.and_then(|c| f.get(c)).and_then(|v| v.parse::<i64>().ok());
        sum += num(installs).unwrap_or(0);
        let day = date.and_then(|c| f.get(c)).unwrap_or(&"").to_string();
        if day >= last.0 {
            if let Some(a) = num(active) {
                last = (day, json!(a));
            }
        }
    }
    json!({ "installs": sum, "active": last.1, "date": last.0 })
}

async fn android_totals(token: &str, bucket: &str, package: &str, cache: &Cache) -> Result<Value, String> {
    let reports = install_reports(token, bucket, package).await?;
    if reports.is_empty() {
        return Ok(Value::Null);
    }
    let mut jobs = Vec::new();
    let mut months: Vec<Value> = vec![Value::Null; reports.len()];
    for (i, (name, updated)) in reports.iter().enumerate() {
        let key = format!("android:{bucket}:{name}:{updated}");
        if let Some(v) = cache.lock().unwrap().get(&key) {
            months[i] = v.clone();
            continue;
        }
        let (token, url) = (token.to_string(), format!("https://storage.googleapis.com/storage/v1/b/{bucket}/o/{}?alt=media", enc(name)));
        jobs.push(async move {
            let bytes = gcs_get(&token, &url).await?.bytes().await.map_err(|e| e.to_string())?;
            Ok::<_, String>((i, key, parse_installs(&decode(&bytes))))
        });
    }
    for result in parallel(jobs).await {
        let (i, key, month) = result?;
        cache.lock().unwrap().insert(key, month.clone());
        months[i] = month;
    }
    let installs: i64 = months.iter().map(|m| m["installs"].as_i64().unwrap_or(0)).sum();
    // The newest month with a figure (a new month's file can start empty).
    let latest = months.iter().rev().find(|m| !m["active"].is_null());
    Ok(json!({
        "installs": installs,
        "activeDevices": latest.map(|m| m["active"].clone()),
        "activeDevicesDate": latest.map(|m| m["date"].clone()),
    }))
}

// ── All projects ──────────────────────────────────────────────────────────

/// Installs of every project on both stores, sorted by `sort` (total, android or ios), most first.
pub async fn store_installs(ws: &str, projects: Vec<WorkspaceProject>, sort: &str) -> Result<Value, String> {
    let s = settings(ws);
    let vendor = s.get("vendorNumber").and_then(Value::as_str).filter(|v| !v.is_empty()).map(str::to_string);
    let bucket = s.get("playReportsBucket").and_then(Value::as_str).filter(|v| !v.is_empty()).map(str::to_string);
    let cache = load_cache();
    let mut errors: Vec<String> = Vec::new();

    // iOS
    let mut ios: Option<(HashMap<String, String>, HashMap<String, i64>)> = None;
    match &vendor {
        None => errors.push("iOS: no vendor number. Pass vendor_number once (App Store Connect > Payments and Financial Reports, the number at the top left); it is saved for the workspace.".into()),
        Some(vendor) => match apple_ids(ws).await {
            Ok(ids) => match ios_totals(ws, vendor, &cache).await {
                Ok(totals) => ios = Some((ids, totals)),
                Err(e) => errors.push(format!("iOS: {e}")),
            },
            Err(e) => errors.push(format!("iOS: {e}")),
        },
    }

    // Android
    let mut android: HashMap<String, Value> = HashMap::new();
    match (&bucket, play_key(ws)) {
        (None, _) => errors.push("Android: no Play reports bucket. Pass play_bucket once (Play Console > Download reports > Statistics > Copy Cloud Storage URI, gs://pubsite_prod_...); it is saved for the workspace.".into()),
        (_, None) => errors.push("Android: no Google Play service account key in the workspace (android/api-*.json or android/fastlane/play-store-key.json).".into()),
        (Some(bucket), Some(key)) => match google_token(&key).await {
            Err(e) => errors.push(format!("Android: {e}")),
            Ok(token) => {
                for p in &projects {
                    match android_totals(&token, bucket, &p.bundle_id, &cache).await {
                        Ok(v) => {
                            android.insert(p.id.clone(), v);
                        }
                        Err(e) => {
                            errors.push(format!("Android: {e}"));
                            break; // the same refusal for every app
                        }
                    }
                }
            }
        },
    }
    save_cache(&cache);

    let mut rows: Vec<Value> = projects
        .iter()
        .map(|p| {
            let a = android.get(&p.id).filter(|v| !v.is_null());
            let android_installs = a.and_then(|v| v["installs"].as_i64());
            let ios_installs = ios.as_ref().and_then(|(ids, totals)| ids.get(&p.bundle_id).map(|id| totals.get(id).copied().unwrap_or(0)));
            json!({
                "id": p.id,
                "appName": p.app_name,
                "bundleId": p.bundle_id,
                "android": android_installs,
                "androidActiveDevices": a.map(|v| v["activeDevices"].clone()),
                "ios": ios_installs,
                "total": android_installs.unwrap_or(0) + ios_installs.unwrap_or(0),
            })
        })
        .collect();
    let key = match sort {
        "android" | "ios" => sort,
        _ => "total",
    };
    rows.sort_by(|a, b| b[key].as_i64().unwrap_or(-1).cmp(&a[key].as_i64().unwrap_or(-1)).then_with(|| a["appName"].as_str().cmp(&b["appName"].as_str())));
    for (i, row) in rows.iter_mut().enumerate() {
        row["rank"] = json!(i + 1);
    }
    let sum = |k: &str| rows.iter().filter_map(|r| r[k].as_i64()).sum::<i64>();
    Ok(json!({
        "sortedBy": key,
        "until": (Utc::now().date_naive() - Duration::days(1)).to_string(),
        "totals": { "android": sum("android"), "ios": sum("ios"), "total": sum("total") },
        "projects": rows,
        "errors": errors,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_only_first_downloads() {
        let tsv = "Provider\tSKU\tUnits\tProduct Type Identifier\tApple Identifier\nAPPLE\ta\t5\t1F\t111\nAPPLE\ta\t7\t7F\t111\nAPPLE\ta\t2\t1T\t111\nAPPLE\tb\t3\t1\t222\nAPPLE\tb\t1\t3F\t222\n";
        let units = parse_sales(tsv);
        assert_eq!(units["111"], 7);
        assert_eq!(units["222"], 3);
    }

    #[test]
    fn sums_play_installs_and_takes_last_active() {
        let csv = "Date,Package Name,Daily Device Installs,Daily User Installs,Active Device Installs\n2026-11-01,com.a,4,3,100\n2026-11-02,com.a,6,5,104\n";
        let mut bytes = vec![0xFF, 0xFE];
        bytes.extend(csv.encode_utf16().flat_map(|u| u.to_le_bytes()));
        let month = parse_installs(&decode(&bytes));
        assert_eq!(month["installs"], 8);
        assert_eq!(month["active"], 104);
        assert_eq!(month["date"], "2026-11-02");
    }

    #[test]
    fn a_missing_month_becomes_its_days_within_a_year() {
        let yesterday = NaiveDate::from_ymd_opt(2026, 12, 9).unwrap();
        assert_eq!(Period::Month(2026, 12).parts(yesterday).len(), 9);
        assert_eq!(Period::Year(2026).parts(yesterday).len(), 12);
        assert!(Period::Month(2024, 1).parts(yesterday).is_empty());
    }
}
