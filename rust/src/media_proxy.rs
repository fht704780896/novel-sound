//! Local HTTP media proxy for the loopback adapter.
//!
//! The player never talks to a source CDN directly. It opens
//! `http://127.0.0.1:<port>/media/<token>/<asset>`, and this module performs
//! the real upstream request with the source's User-Agent / Referer / Cookie,
//! follows redirects while re-applying those headers, forwards Range, rewrites
//! HLS playlists to the same loopback origin, and optionally serves a CENC
//! clear stream (`?decrypt=1`) using the core's existing MP4 index.
//!
//! Session layout mirrors the reference implementation: one token per
//! playback, many opaque asset ids under that token (segments, keys, variants).
//! Asset ids are derived from the upstream URL, so a rewritten playlist yields
//! stable, repeatable local URLs.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use axum::body::{Body, Bytes};
use axum::extract::{Path, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use futures::StreamExt;
use rand::rngs::OsRng;
use rand::RngCore;
use sha2::{Digest, Sha256};

use crate::endpoints::video::{apply_cenc_index, build_cenc_index, CencIndex};
use crate::network::ClientCache;
use crate::server::AppState;

const MAX_SESSIONS: usize = 8;
const SESSION_IDLE_TTL: Duration = Duration::from_secs(10 * 60);
const MAX_ASSETS_PER_SESSION: usize = 512;
const TOKEN_BYTES: usize = 24;
const ASSET_ID_BYTES: usize = 12;
const UPSTREAM_REDIRECTS: usize = 10;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const READ_TIMEOUT: Duration = Duration::from_secs(30);
const HEADER_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_PLAYLIST_BYTES: usize = 4 * 1024 * 1024;
const MAX_MOOV_PROBE_BYTES: u64 = 2 * 1024 * 1024;

/// One opaque local resource under a playback session.
#[derive(Debug, Clone)]
struct Asset {
    url: String,
    ext: String,
    /// Set for inline assets (e.g. an HLS key supplied by the resolver).
    inline: Option<Vec<u8>>,
    content_type: Option<String>,
    /// Each quality variant can carry a different CENC key, so the key and
    /// its derived index belong to the asset, not the session.
    cenc_key: Option<Vec<u8>>,
    cenc_index: Arc<Mutex<Option<Arc<CencIndex>>>>,
    last_access: Instant,
}

#[derive(Debug)]
struct Session {
    headers: Vec<(String, String)>,
    /// HLS key applies to the whole playlist.
    hls_key: Option<Vec<u8>>,
    assets: HashMap<String, Asset>,
    last_access: Instant,
}

/// Shared state of the proxy. Cheap to clone: everything is behind locks.
pub struct MediaProxy {
    sessions: Mutex<HashMap<String, Session>>,
    origin: RwLock<String>,
}

impl Default for MediaProxy {
    fn default() -> Self {
        Self::new()
    }
}

/// What the resolver hands to the player. Only `url` crosses the bridge;
/// `token` is kept so the player can release the session on dispose.
#[derive(Debug, Clone)]
pub struct MediaSession {
    pub token: String,
    pub url: String,
}

#[derive(Debug, Clone, Default)]
pub struct OpenRequest {
    pub url: String,
    /// Source headers (User-Agent / Referer / Cookie / ...). Values are
    /// applied verbatim on every upstream request, including after redirects.
    pub headers: Vec<(String, String)>,
    pub cenc_key: Option<Vec<u8>>,
    /// AES-128 HLS key. When present, `#EXT-X-KEY` URIs are served from an
    /// inline local asset instead of being fetched from the source host.
    pub hls_key: Option<Vec<u8>>,
}

impl MediaProxy {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
            origin: RwLock::new(String::new()),
        }
    }

    /// Called once the loopback listener has bound its actual port.
    pub fn set_origin(&self, origin: impl Into<String>) {
        *self.origin.write().expect("media proxy origin lock") = origin.into();
    }

    pub fn origin(&self) -> String {
        self.origin.read().expect("media proxy origin lock").clone()
    }

    /// Creates a session and its entry asset. Returns the loopback URL the
    /// player should open.
    pub fn open(&self, req: OpenRequest) -> Result<MediaSession, String> {
        // Before `serve()` binds, no local origin exists. Test fixtures use a
        // fresh proxy to exercise key patching without generating fake URLs.
        if self
            .origin
            .read()
            .expect("media proxy origin lock")
            .is_empty()
        {
            return Err("media proxy origin not configured".to_string());
        }
        if !is_http_url(&req.url) {
            return Err(format!("unsupported media URL: {}", req.url));
        }
        let mut seed = [0u8; TOKEN_BYTES];
        OsRng.fill_bytes(&mut seed);
        let token = hex::encode(seed);
        let ext = asset_ext(&req.url);
        let now = Instant::now();
        let session = Session {
            headers: req.headers,
            hls_key: req.hls_key,
            assets: HashMap::new(),
            last_access: now,
        };
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| "media session lock poisoned")?;
        prune_locked(&mut sessions, now);
        sessions.insert(token.clone(), session);
        let url = register_asset_locked(
            &mut sessions,
            &self.origin.read().expect("media proxy origin lock"),
            &token,
            &req.url,
            &ext,
            None,
            req.cenc_key.clone(),
        )?;
        let url = with_decrypt_flag(url, req.cenc_key.is_some());
        Ok(MediaSession { token, url })
    }

    /// Registers (or reuses) an asset inside an existing session. Used by the
    /// playlist rewriter for every segment and variant URI.
    pub fn asset_url(&self, token: &str, url: &str, ext: &str) -> Result<String, String> {
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| "media session lock poisoned")?;
        register_asset_locked(
            &mut sessions,
            &self.origin.read().expect("media proxy origin lock"),
            token,
            url,
            ext,
            None,
            None,
        )
    }

    /// Registers a variant stream under an existing session with its own CENC
    /// key, so one session can cover every quality of one episode.
    pub fn asset_url_with_key(
        &self,
        token: &str,
        url: &str,
        key: Option<Vec<u8>>,
    ) -> Result<String, String> {
        let ext = asset_ext(url);
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| "media session lock poisoned")?;
        let has_key = key.is_some();
        let local = register_asset_locked(
            &mut sessions,
            &self.origin.read().expect("media proxy origin lock"),
            token,
            url,
            &ext,
            None,
            key,
        )?;
        Ok(with_decrypt_flag(local, has_key))
    }

    pub fn close(&self, token: &str) {
        if let Ok(mut sessions) = self.sessions.lock() {
            sessions.remove(token);
        }
    }

    pub fn close_all(&self) {
        if let Ok(mut sessions) = self.sessions.lock() {
            sessions.clear();
        }
    }

    fn register_inline(&self, token: &str, url: &str, key: &[u8]) -> Result<String, String> {
        let mut sessions = self
            .sessions
            .lock()
            .map_err(|_| "media session lock poisoned")?;
        register_asset_locked(
            &mut sessions,
            &self.origin.read().expect("media proxy origin lock"),
            token,
            url,
            "key",
            Some(InlineAsset {
                bytes: key.to_vec(),
                content_type: "application/octet-stream".to_string(),
            }),
            None,
        )
    }

    /// Rewrites all URI attributes on HLS tag lines and every playlist URL
    /// line to loopback URLs under `token`.
    fn rewrite_playlist(&self, token: &str, source: &str, body: &str) -> String {
        let base = url::Url::parse(source).ok();
        let key_bytes = {
            let sessions = match self.sessions.lock() {
                Ok(s) => s,
                Err(_) => return body.to_string(),
            };
            sessions.get(token).and_then(|s| s.hls_key.clone())
        };
        let mut out = String::with_capacity(body.len() + 128);
        for raw in body.lines() {
            let line = raw.trim_end_matches('\r');
            if let Some(tag) = line.strip_prefix('#') {
                if has_uri_attribute(tag) {
                    let key_bytes = key_bytes.as_deref();
                    let mut replaced = String::with_capacity(line.len());
                    replaced.push('#');
                    replaced.push_str(&replace_uri_attrs(tag, |uri| {
                        if tag.starts_with("EXT-X-KEY") {
                            if let Some(key) = key_bytes {
                                if let Ok(local) = self.register_inline(token, uri, key) {
                                    return local;
                                }
                            }
                        }
                        self.proxy_uri(token, base.as_ref(), uri)
                    }));
                    out.push_str(&replaced);
                } else {
                    out.push_str(line);
                }
            } else if !line.trim().is_empty() {
                out.push_str(&self.proxy_uri(token, base.as_ref(), line.trim()));
            } else {
                out.push_str(line);
            }
            out.push('\n');
        }
        out
    }

    fn proxy_uri(&self, token: &str, base: Option<&url::Url>, uri: &str) -> String {
        if uri.starts_with("data:") || uri.starts_with('#') {
            return uri.to_string();
        }
        let abs = match base.and_then(|b| b.join(uri).ok()) {
            Some(u) => u.to_string(),
            None => uri.to_string(),
        };
        self.asset_url(token, &abs, &asset_ext(&abs)).unwrap_or(abs)
    }

    /// Rejects a proxy URL that points back at our own listener (a rewritten
    /// playlist must never create a request loop).
    fn is_self_url(&self, url: &str) -> bool {
        let Ok(parsed) = url::Url::parse(url) else {
            return false;
        };
        let origin = self.origin();
        let Ok(own) = url::Url::parse(&origin) else {
            return false;
        };
        parsed.host_str() == own.host_str()
            && parsed.port_or_known_default() == own.port_or_known_default()
    }
}

fn prune_locked(sessions: &mut HashMap<String, Session>, now: Instant) {
    sessions.retain(|_, s| now.duration_since(s.last_access) < SESSION_IDLE_TTL);
    while sessions.len() >= MAX_SESSIONS {
        let Some(oldest) = sessions
            .iter()
            .min_by_key(|(_, s)| s.last_access)
            .map(|(token, _)| token.clone())
        else {
            break;
        };
        sessions.remove(&oldest);
    }
}

/// Bytes served directly from the core instead of being fetched upstream
/// (currently only AES-128 HLS keys supplied by the resolver).
struct InlineAsset {
    bytes: Vec<u8>,
    content_type: String,
}

fn register_asset_locked(
    sessions: &mut HashMap<String, Session>,
    origin: &str,
    token: &str,
    url: &str,
    ext: &str,
    inline: Option<InlineAsset>,
    cenc_key: Option<Vec<u8>>,
) -> Result<String, String> {
    let now = Instant::now();
    let session = sessions
        .get_mut(token)
        .ok_or_else(|| format!("unknown media session: {token}"))?;
    if inline.is_none() && session.assets.len() >= MAX_ASSETS_PER_SESSION {
        let oldest = session
            .assets
            .iter()
            .min_by_key(|(_, a)| a.last_access)
            .map(|(id, _)| id.clone());
        if let Some(id) = oldest {
            session.assets.remove(&id);
        }
    }
    let (inline_bytes, content_type) = match inline {
        Some(asset) => (Some(asset.bytes), Some(asset.content_type)),
        None => (None, None),
    };
    let mut digest = Sha256::new();
    digest.update(url.as_bytes());
    digest.update(b"\0");
    digest.update(ext.as_bytes());
    let sum = digest.finalize();
    let id = format!("{}.{}", hex::encode(&sum[..ASSET_ID_BYTES]), ext);
    session.assets.insert(
        id.clone(),
        Asset {
            url: url.to_string(),
            ext: ext.to_string(),
            inline: inline_bytes,
            content_type,
            cenc_key,
            cenc_index: Arc::new(Mutex::new(None)),
            last_access: now,
        },
    );
    session.last_access = now;
    Ok(format!("{origin}/media/{token}/{id}"))
}

/// Encrypted assets must be requested through the proxy's plaintext view;
/// the player no longer carries the key after switching to the loopback URL.
fn with_decrypt_flag(url: String, encrypted: bool) -> String {
    if !encrypted {
        return url;
    }
    if url.contains('?') {
        format!("{url}&decrypt=1")
    } else {
        format!("{url}?decrypt=1")
    }
}

fn is_http_url(url: &str) -> bool {
    url::Url::parse(url)
        .map(|u| matches!(u.scheme(), "http" | "https") && u.host_str().is_some())
        .unwrap_or(false)
}

fn asset_ext(url: &str) -> String {
    let path = url::Url::parse(url)
        .map(|u| u.path().to_string())
        .unwrap_or_else(|_| url.split('?').next().unwrap_or("").to_string());
    let name = path.rsplit('/').next().unwrap_or("");
    let ext = name.rsplit_once('.').map(|(_, e)| e).unwrap_or("");
    let ext: String = ext
        .chars()
        .take(8)
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect();
    if ext.is_empty() {
        "bin".to_string()
    } else {
        ext
    }
}

fn has_uri_attribute(tag: &str) -> bool {
    tag.starts_with("EXT-X-KEY")
        || tag.starts_with("EXT-X-MAP")
        || tag.starts_with("EXT-X-MEDIA")
        || tag.starts_with("EXT-X-I-FRAME-STREAM-INF")
        || tag.starts_with("EXT-X-SESSION-KEY")
}

/// Replaces every `URI="..."` attribute on a tag line. Attribute values in
/// HLS cannot contain an unescaped quote, so a simple scanner is sufficient.
fn replace_uri_attrs(tag: &str, mut rewrite: impl FnMut(&str) -> String) -> String {
    let mut out = String::with_capacity(tag.len());
    let mut rest = tag;
    while let Some(pos) = rest.find("URI=\"") {
        out.push_str(&rest[..pos]);
        out.push_str("URI=\"");
        let after = &rest[pos + 5..];
        if let Some(end) = after.find('"') {
            out.push_str(&rewrite(&after[..end]));
            out.push('"');
            rest = &after[end + 1..];
        } else {
            rest = after;
            break;
        }
    }
    out.push_str(rest);
    out
}

fn media_client() -> Option<reqwest::Client> {
    static CLIENT: ClientCache<reqwest::Client> = ClientCache::new();
    CLIENT
        .get(|policy| {
            let _ = rustls::crypto::ring::default_provider().install_default();
            policy
                .configure(reqwest::Client::builder())
                .redirect(reqwest::redirect::Policy::none())
                .connect_timeout(CONNECT_TIMEOUT)
                .read_timeout(READ_TIMEOUT)
                .build()
                .map_err(|e| format!("build media proxy client: {e}"))
        })
        .ok()
}

/// Session data needed by the request handler, cloned out so no lock is held
/// across network I/O.
#[derive(Debug, Clone)]
struct SessionView {
    headers: Vec<(String, String)>,
}

fn session_view(proxy: &MediaProxy, token: &str) -> Option<SessionView> {
    let sessions = proxy.sessions.lock().ok()?;
    let s = sessions.get(token)?;
    Some(SessionView {
        headers: s.headers.clone(),
    })
}

fn asset_view(proxy: &MediaProxy, token: &str, id: &str) -> Option<Asset> {
    let mut sessions = proxy.sessions.lock().ok()?;
    let s = sessions.get_mut(token)?;
    let asset = s.assets.get_mut(id)?;
    asset.last_access = Instant::now();
    s.last_access = Instant::now();
    Some(asset.clone())
}

fn query_value(query: Option<&str>, key: &str) -> Option<String> {
    query.and_then(|q| {
        url::form_urlencoded::parse(q.as_bytes())
            .find(|(k, _)| k.as_ref() == key)
            .map(|(_, v)| v.into_owned())
    })
}

/// Performs the upstream request, re-applying the source headers after each
/// redirect. Returns the final response; redirect resolution is bounded.
async fn upstream_response(
    client: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
    incoming: &HeaderMap,
    method: Method,
    proxy: &MediaProxy,
) -> Result<reqwest::Response, String> {
    let mut current = url.to_string();
    for _ in 0..=UPSTREAM_REDIRECTS {
        let parsed = url::Url::parse(&current).map_err(|e| format!("bad media URL: {e}"))?;
        if !matches!(parsed.scheme(), "http" | "https") || proxy.is_self_url(&current) {
            return Err("refusing unsafe media URL".to_string());
        }
        let mut request = client.request(method.clone(), current.clone());
        for (name, value) in headers {
            if name.eq_ignore_ascii_case("host")
                || name.eq_ignore_ascii_case("content-length")
                || name.eq_ignore_ascii_case("transfer-encoding")
            {
                continue;
            }
            request = request.header(name.as_str(), value.as_str());
        }
        // Derive Origin from the source Referer when present; some CDNs check it.
        let origin = headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("referer"))
            .and_then(|(_, v)| url::Url::parse(v).ok())
            .map(|u| u.origin().ascii_serialization());
        if let Some(origin) = origin {
            request = request.header(header::ORIGIN, origin);
        }
        for name in [header::RANGE, header::IF_RANGE] {
            if let Some(value) = incoming.get(&name).and_then(|v| v.to_str().ok()) {
                request = request.header(name, value);
            }
        }
        let response = tokio::time::timeout(HEADER_TIMEOUT, request.send())
            .await
            .map_err(|_| "media proxy: upstream header timeout".to_string())?
            .map_err(|e| format!("media proxy: upstream request failed: {e}"))?;
        if response.status().is_redirection() {
            if let Some(location) = response.headers().get(header::LOCATION) {
                let location = location
                    .to_str()
                    .map_err(|_| "media proxy: non-UTF8 redirect".to_string())?;
                current = parsed
                    .join(location)
                    .map_err(|e| format!("media proxy: bad redirect: {e}"))?
                    .to_string();
                continue;
            }
        }
        return Ok(response);
    }
    Err("media proxy: too many redirects".to_string())
}

/// Builds a body for an axum response, mapping stream errors to a type axum
/// can turn into an aborted response.
fn stream_body(
    stream: impl futures::Stream<Item = Result<Bytes, reqwest::Error>> + Send + 'static,
    label: String,
) -> Body {
    Body::from_stream(stream.map(move |chunk| match chunk {
        Ok(bytes) => Ok(bytes),
        Err(error) => {
            log::warn!("media proxy body read failed for {label}: {error}");
            Err(axum::Error::new(error))
        }
    }))
}

/// Same as `stream_body`, but decrypts each chunk at its absolute file offset
/// using the CENC index built from the source's `moov` box.
fn stream_body_decrypted(
    stream: impl futures::Stream<Item = Result<Bytes, reqwest::Error>> + Send + 'static,
    start: u64,
    index: Arc<CencIndex>,
    key: Vec<u8>,
    label: String,
) -> Body {
    let mut pos = start;
    let body = stream.map(move |chunk| {
        let mut bytes = match chunk {
            Ok(bytes) => bytes.to_vec(),
            Err(error) => {
                log::warn!("media proxy decrypted body read failed for {label}: {error}");
                return Err(axum::Error::new(error));
            }
        };
        if let Err(error) = apply_cenc_index(&mut bytes, pos, &index, &key) {
            log::warn!("media proxy cenc decrypt at {pos}: {error}");
        }
        pos = pos.saturating_add(bytes.len() as u64);
        Ok::<Bytes, axum::Error>(Bytes::from(bytes))
    });
    Body::from_stream(body)
}

/// Range start from an upstream `Content-Range: bytes 100-199/500`.
fn content_range_start(headers: &HeaderMap) -> u64 {
    headers
        .get(header::CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("bytes "))
        .and_then(|v| v.split_once('-'))
        .and_then(|(start, _)| start.trim().parse().ok())
        .unwrap_or(0)
}

fn cenc_total_size(headers: &HeaderMap) -> Option<u64> {
    let value = headers.get(header::CONTENT_RANGE)?.to_str().ok()?;
    let (_, total) = value.rsplit_once('/')?;
    total.parse().ok()
}

fn find_moov(data: &[u8]) -> Option<(u64, usize)> {
    let mut off = 0usize;
    while off + 8 <= data.len() {
        let size32 = u32::from_be_bytes(data[off..off + 4].try_into().ok()?) as u64;
        let (size, header) = if size32 == 1 {
            if off + 16 > data.len() {
                return None;
            }
            (
                u64::from_be_bytes(data[off + 8..off + 16].try_into().ok()?),
                16usize,
            )
        } else if size32 == 0 {
            (data.len() as u64 - off as u64, 8usize)
        } else {
            (size32, 8usize)
        };
        if size < header as u64 || off as u64 + size > data.len() as u64 {
            return None;
        }
        if &data[off + 4..off + 8] == b"moov" {
            return Some((off as u64, size as usize));
        }
        off += size as usize;
    }
    None
}

async fn probe_cenc_index(
    client: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
) -> Option<Arc<CencIndex>> {
    let mut request = client.get(url);
    for (name, value) in headers {
        request = request.header(name.as_str(), value.as_str());
    }
    request = request.header(
        header::RANGE,
        format!("bytes=0-{}", MAX_MOOV_PROBE_BYTES - 1),
    );
    let response = tokio::time::timeout(HEADER_TIMEOUT, request.send())
        .await
        .ok()?
        .ok()?;
    let total = cenc_total_size(response.headers()).unwrap_or(u64::MAX);
    let mut buf = Vec::new();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.ok()?;
        if buf.len() + chunk.len() > MAX_MOOV_PROBE_BYTES as usize {
            break;
        }
        buf.extend_from_slice(&chunk);
    }
    let (moov_off, size) = find_moov(&buf)?;
    let off = moov_off as usize;
    let index = build_cenc_index(&buf[off..off + size], moov_off, total).ok()??;
    Some(Arc::new(index))
}

async fn ensure_cenc_index(
    asset: &Asset,
    client: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
) -> Option<Arc<CencIndex>> {
    // `Asset` clones share this Arc with the stored asset, so the probe result
    // is cached for later Range requests without holding the session lock.
    if let Some(index) = asset.cenc_index.lock().ok()?.clone() {
        return Some(index);
    }
    let index = probe_cenc_index(client, url, headers).await?;
    *asset.cenc_index.lock().ok()? = Some(index.clone());
    Some(index)
}

/// axum handler for `GET /media/{token}/{asset}` (axum also routes HEAD here).
pub(crate) async fn handler(
    State(state): State<AppState>,
    Path((token, asset)): Path<(String, String)>,
    request: Request,
) -> Response {
    // Keep the opaque path id for body-read diagnostics before `asset` is
    // shadowed by the resolved session asset below. Log every request before
    // the Host/Origin guard so a refusal is distinguishable from a request
    // that never reached this route.
    let asset_label = asset.clone();
    let method = request.method().clone();
    let incoming_range = request
        .headers()
        .get(header::RANGE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("-")
        .to_string();
    log::info!("media proxy request asset={asset_label} method={method} range={incoming_range}");
    if let Some(reason) = crate::server::refusal(request.headers(), state.port, state.mode) {
        log::warn!("media proxy refused: {reason}");
        return crate::server::refuse(StatusCode::FORBIDDEN, reason);
    }
    let proxy = &state.server.media_proxy;
    let Some(asset) = asset_view(proxy, &token, &asset) else {
        return crate::server::refuse(StatusCode::NOT_FOUND, "unknown media asset");
    };
    let Some(view) = session_view(proxy, &token) else {
        return crate::server::refuse(StatusCode::NOT_FOUND, "unknown media session");
    };
    if let Some(bytes) = asset.inline {
        return Response::builder()
            .status(StatusCode::OK)
            .header(header::CACHE_CONTROL, "no-store")
            .header(
                header::CONTENT_TYPE,
                asset
                    .content_type
                    .as_deref()
                    .unwrap_or("application/octet-stream"),
            )
            .body(Body::from(bytes))
            .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response());
    }
    let Some(client) = media_client() else {
        return crate::server::refuse(StatusCode::BAD_GATEWAY, "media proxy client unavailable");
    };
    let incoming = request.headers().clone();
    let query = request.uri().query();
    let decrypt = query_value(query, "decrypt").as_deref() == Some("1");
    let response =
        match upstream_response(&client, &asset.url, &view.headers, &incoming, method, proxy).await
        {
            Ok(r) => r,
            Err(error) => {
                log::warn!("media proxy {}: {error}", asset.url);
                return crate::server::refuse(
                    StatusCode::BAD_GATEWAY,
                    "upstream media request failed",
                );
            }
        };
    log::info!(
        "media proxy upstream asset={asset_label} status={} type={} len={} range={}",
        response.status().as_u16(),
        response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("-"),
        response
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("-"),
        response
            .headers()
            .get(header::CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("-"),
    );

    let status =
        StatusCode::from_u16(response.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let mut builder = Response::builder()
        .status(status)
        .header(header::CACHE_CONTROL, "no-store")
        .header(header::REFERRER_POLICY, "no-referrer");
    // reqwest is built without transparent decompression, so the body is
    // exactly what the source sent. Dropping Content-Encoding here would
    // make OkHttp/ExoPlayer treat compressed bytes as media and fail with
    // an I/O error after a successful loopback connect.
    for name in [
        header::CONTENT_TYPE,
        header::CONTENT_ENCODING,
        header::CONTENT_RANGE,
        header::ACCEPT_RANGES,
        header::ETAG,
        header::LAST_MODIFIED,
    ] {
        if let Some(value) = response.headers().get(&name).and_then(|v| v.to_str().ok()) {
            if let Ok(value) = HeaderValue::from_str(value) {
                builder = builder.header(name, value);
            }
        }
    }

    let is_playlist = asset.ext == "m3u8"
        || response
            .headers()
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.contains("mpegurl") || v.contains("m3u8"));

    if is_playlist {
        let mut buf = Vec::new();
        let mut stream = response.bytes_stream();
        while let Some(chunk) = stream.next().await {
            match chunk {
                Ok(chunk) => {
                    if buf.len().saturating_add(chunk.len()) > MAX_PLAYLIST_BYTES {
                        return crate::server::refuse(
                            StatusCode::PAYLOAD_TOO_LARGE,
                            "playlist too large",
                        );
                    }
                    buf.extend_from_slice(&chunk);
                }
                Err(error) => {
                    log::warn!("media proxy playlist read: {error}");
                    return crate::server::refuse(StatusCode::BAD_GATEWAY, "playlist read failed");
                }
            }
        }
        let text = String::from_utf8_lossy(&buf);
        let rewritten = if text.contains("#EXTM3U") {
            proxy.rewrite_playlist(&token, &asset.url, &text)
        } else {
            text.into_owned()
        };
        return builder
            .header(header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
            .header(header::CONTENT_LENGTH, rewritten.len().to_string())
            .body(Body::from(rewritten))
            .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response());
    }

    // Do not forward upstream Content-Length here. The body is streamed and
    // may be rewritten in place by CENC decryption; if the upstream transfer
    // ends early, a declared length makes OkHttp/ExoPlayer report
    // "unexpected end of stream" after the loopback connect succeeded. Let
    // hyper frame the stream with chunked encoding instead. Content-Range is
    // still forwarded above, so players keep the byte range metadata.

    // Read the range start before `bytes_stream()` consumes the response.
    let range_start = content_range_start(response.headers());
    let stream = response.bytes_stream();
    if decrypt {
        if let (Some(key), Some(index)) = (
            asset.cenc_key.clone(),
            ensure_cenc_index(&asset, &client, &asset.url, &view.headers).await,
        ) {
            return builder
                .body(stream_body_decrypted(
                    stream,
                    range_start,
                    index,
                    key,
                    asset_label,
                ))
                .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response());
        }
        log::warn!(
            "media proxy decrypt requested without a usable CENC index: {}",
            asset.url
        );
    }
    builder
        .body(stream_body(stream, asset_label))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn proxy() -> MediaProxy {
        let proxy = MediaProxy::new();
        proxy.set_origin("http://127.0.0.1:18921");
        proxy
    }

    #[test]
    fn open_returns_loopback_url_and_close_drops_session() {
        let proxy = proxy();
        let session = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/v/1.mp4?token=abc".to_string(),
                ..Default::default()
            })
            .unwrap();
        assert!(session.url.starts_with("http://127.0.0.1:18921/media/"));
        assert!(session.url.ends_with(".mp4"));
        assert_eq!(session.token.len(), TOKEN_BYTES * 2);
        proxy.close(&session.token);
        assert!(proxy.sessions.lock().unwrap().is_empty());
    }

    #[test]
    fn asset_ids_are_stable_and_separate_per_url() {
        let proxy = proxy();
        let session = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/a.mp4".to_string(),
                ..Default::default()
            })
            .unwrap();
        let one = proxy
            .asset_url(&session.token, "https://cdn.example.com/seg1.ts", "ts")
            .unwrap();
        let again = proxy
            .asset_url(&session.token, "https://cdn.example.com/seg1.ts", "ts")
            .unwrap();
        let other = proxy
            .asset_url(&session.token, "https://cdn.example.com/seg2.ts", "ts")
            .unwrap();
        assert_eq!(one, again);
        assert_ne!(one, other);
    }

    #[test]
    fn encrypted_assets_get_the_plaintext_flag() {
        let proxy = proxy();
        let clear = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/clear.mp4".to_string(),
                ..Default::default()
            })
            .unwrap();
        assert!(!clear.url.contains("decrypt=1"));
        let encrypted = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/enc.mp4".to_string(),
                cenc_key: Some(vec![3u8; 16]),
                ..Default::default()
            })
            .unwrap();
        assert!(encrypted.url.ends_with("?decrypt=1"));
        let variant = proxy
            .asset_url_with_key(
                &encrypted.token,
                "https://cdn.example.com/enc_720.mp4",
                Some(vec![4u8; 16]),
            )
            .unwrap();
        assert!(variant.ends_with("?decrypt=1"));
    }

    #[test]
    fn session_cap_evicts_oldest() {
        let proxy = proxy();
        let mut tokens = Vec::new();
        for i in 0..MAX_SESSIONS {
            let s = proxy
                .open(OpenRequest {
                    url: format!("https://cdn.example.com/{i}.mp4"),
                    ..Default::default()
                })
                .unwrap();
            tokens.push(s.token);
        }
        let extra = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/extra.mp4".to_string(),
                ..Default::default()
            })
            .unwrap();
        let sessions = proxy.sessions.lock().unwrap();
        assert_eq!(sessions.len(), MAX_SESSIONS);
        assert!(!sessions.contains_key(&tokens[0]));
        assert!(sessions.contains_key(&extra.token));
    }

    #[test]
    fn asset_ext_handles_relative_and_query_urls() {
        assert_eq!(asset_ext("https://x/y/movie.MP4?a=b"), "mp4");
        assert_eq!(asset_ext("https://x/y/list.m3u8"), "m3u8");
        assert_eq!(asset_ext("https://x/y/noext"), "bin");
    }

    #[test]
    fn uri_attributes_are_rewritten_without_touching_other_attributes() {
        let tag = "EXT-X-KEY:METHOD=AES-128,URI=\"/key/1\",IV=0x1234";
        let out = replace_uri_attrs(tag, |uri| format!("/media/t/k/{uri}"));
        assert_eq!(
            out,
            "EXT-X-KEY:METHOD=AES-128,URI=\"/media/t/k//key/1\",IV=0x1234"
        );
    }

    #[test]
    fn playlist_rewrite_proxies_segments_and_keeps_data_uris() {
        let proxy = proxy();
        let session = proxy
            .open(OpenRequest {
                url: "https://cdn.example.com/hls/index.m3u8".to_string(),
                hls_key: Some(vec![7u8; 16]),
                ..Default::default()
            })
            .unwrap();
        let body = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"/key.bin\"\n#EXT-X-MAP:URI=\"init.mp4\"\nseg/1.ts\ndata:text/plain,keep\n";
        let out = proxy.rewrite_playlist(
            &session.token,
            "https://cdn.example.com/hls/index.m3u8",
            body,
        );
        assert!(out.starts_with("#EXTM3U"));
        assert!(out.contains("URI=\"http://127.0.0.1:18921/media/"));
        assert!(out.contains("/media/"));
        assert!(out.contains("data:text/plain,keep"));
        assert!(!out.contains("\nseg/1.ts\n"));
        let sessions = proxy.sessions.lock().unwrap();
        assert!(sessions[&session.token].assets.len() >= 3);
    }

    #[test]
    fn range_start_parses_upstream_content_range() {
        let mut headers = HeaderMap::new();
        headers.insert(
            header::CONTENT_RANGE,
            HeaderValue::from_static("bytes 1024-2047/9999"),
        );
        assert_eq!(content_range_start(&headers), 1024);
        assert_eq!(cenc_total_size(&headers), Some(9999));
    }

    #[test]
    fn find_moov_walks_boxes() {
        let mut data = Vec::new();
        data.extend_from_slice(&8u32.to_be_bytes());
        data.extend_from_slice(b"free");
        let moov = vec![0u8; 24];
        let mut box_bytes = Vec::new();
        box_bytes.extend_from_slice(&((moov.len() + 8) as u32).to_be_bytes());
        box_bytes.extend_from_slice(b"moov");
        box_bytes.extend_from_slice(&moov);
        data.extend_from_slice(&box_bytes);
        assert_eq!(find_moov(&data), Some((8, 32)));
    }

    #[test]
    fn self_url_is_rejected() {
        let proxy = proxy();
        assert!(proxy.is_self_url("http://127.0.0.1:18921/media/a/b"));
        assert!(!proxy.is_self_url("https://cdn.example.com/a"));
    }
}
