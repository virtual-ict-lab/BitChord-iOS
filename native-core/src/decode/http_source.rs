//! An HTTP media source: ranged fetches into a shared buffer, read and
//! seeked like a file.

use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use symphonia::core::io::MediaSource;

pub(super) struct StreamBuffer {
    pub(super) data: Vec<u8>,
    /// File offset of `data[0]`.
    pub(super) start: u64,
    pub(super) read_pos: u64,
    pub(super) total_len: Option<u64>,
    // Preserve the strong validator across seeks as well as successive ranges.
    pub(super) etag: Option<String>,
    pub(super) fetch_dead: bool,
    pub(super) fetch_error: Option<String>,
}

impl StreamBuffer {
    fn restart(&mut self, from: u64) {
        // The new GET starts at `from`. A last read from the previous GET may
        // have landed after seek decided to restart. Keeping that tail would
        // append the same bytes twice and shift every subsequent file offset.
        self.data.clear();
        self.start = from;
        self.read_pos = from;
        self.fetch_dead = false;
        self.fetch_error = None;
    }

    pub(super) fn end(&self) -> u64 {
        self.start + self.data.len() as u64
    }

    /// Bytes already fetched that sit at or after `read_pos`. Zero when the
    /// cursor has been left behind `start` (a seek restarted the window
    /// without moving the cursor — the old `loaded()` treated that as a
    /// huge positive length and the read path underflowed).
    pub(super) fn loaded(&self) -> u64 {
        if self.read_pos < self.start {
            0
        } else {
            self.end().saturating_sub(self.read_pos)
        }
    }

    /// Index of `read_pos` inside `data`, if it still lands in the window.
    pub(super) fn cursor(&self) -> Option<usize> {
        let rel = self.read_pos.checked_sub(self.start)?;
        let rel = usize::try_from(rel).ok()?;
        (rel <= self.data.len()).then_some(rel)
    }
}

pub(super) fn lock_buf(mutex: &Mutex<StreamBuffer>) -> std::sync::MutexGuard<'_, StreamBuffer> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) fn lock_handle(
    mutex: &Mutex<Option<JoinHandle<()>>>,
) -> std::sync::MutexGuard<'_, Option<JoinHandle<()>>> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) struct FetchState {
    pub(super) buffer: Mutex<StreamBuffer>,
    pub(super) cond: Condvar,
    /// Generation counter — incremented on every range restart so a stale
    /// fetcher from a superseded request cannot keep writing.
    pub(super) generation: AtomicU64,
    pub(super) kill: AtomicBool,
}

impl FetchState {
    fn cancelled(&self, generation: u64) -> bool {
        self.kill.load(Ordering::SeqCst) || self.generation.load(Ordering::SeqCst) != generation
    }
}

/// `MediaSource` backed by a background ranged HTTP fetcher.
pub(super) struct HttpMediaSource {
    pub(super) url: String,
    pub(super) headers: HashMap<String, String>,
    pub(super) state: Arc<FetchState>,
    pub(super) fetcher: Mutex<Option<JoinHandle<()>>>,
}

impl HttpMediaSource {
    pub(super) fn open(url: &str, headers: &HashMap<String, String>) -> Result<Self, String> {
        let state = Arc::new(FetchState {
            buffer: Mutex::new(StreamBuffer {
                data: Vec::with_capacity(1 << 20),
                start: 0,
                read_pos: 0,
                total_len: None,
                etag: None,
                fetch_dead: false,
                fetch_error: None,
            }),
            cond: Condvar::new(),
            generation: AtomicU64::new(0),
            kill: AtomicBool::new(false),
        });
        let source = Self {
            url: url.to_string(),
            headers: headers.clone(),
            state: state.clone(),
            fetcher: Mutex::new(None),
        };
        source.spawn_fetch(0).map_err(|e| e.to_string())?;
        Ok(source)
    }

    fn spawn_fetch(&self, from: u64) -> std::io::Result<()> {
        let generation = self.state.generation.fetch_add(1, Ordering::SeqCst) + 1;
        lock_buf(&self.state.buffer).restart(from);
        self.state.kill.store(false, Ordering::SeqCst);
        let url = self.url.clone();
        let headers = self.headers.clone();
        let state = self.state.clone();
        let handle = std::thread::Builder::new()
            .name("native-core-http".into())
            .spawn(move || fetch_loop(url, headers, state, from, generation))
            .inspect_err(|_| {
                let mut buf = lock_buf(&self.state.buffer);
                buf.fetch_dead = true;
                buf.fetch_error = Some("could not start media reader".into());
                self.state.cond.notify_all();
            })?;
        *lock_handle(&self.fetcher) = Some(handle);
        Ok(())
    }
}

/// googlevideo throttles an open-ended `Range: bytes=N-` down to playback
/// speed (~15 kB/s). Bounded 1 MiB ranges arrive at line rate — same as
/// upstream `ChunkedDataSource` (2 MiB there; 1 MiB here because some
/// networks 403 a first range larger than that).
pub(super) const HTTP_CHUNK: u64 = 1 * 1024 * 1024;
const HTTP_TIMEOUT: Duration = Duration::from_secs(20);

/// A partial response may be shorter than the requested range. Its declared
/// end, rather than our request size, determines where the next request starts.
fn partial_response_range(value: Option<&str>, pos: u64) -> Option<(u64, Option<u64>)> {
    let (unit, range) = value?.trim().split_once(' ')?;
    let (bounds, size) = range.split_once('/')?;
    let (first, last) = bounds.split_once('-')?;
    let first: u64 = first.parse().ok()?;
    let last: u64 = last.parse().ok()?;
    let total: Option<u64> = if size == "*" {
        None
    } else {
        Some(size.parse().ok()?)
    };
    if !unit.eq_ignore_ascii_case("bytes") || first != pos || total.is_some_and(|len| last >= len) {
        return None;
    }
    let len = last.checked_add(1)?.checked_sub(first)?;
    (1..=HTTP_CHUNK).contains(&len).then_some((len, total))
}

fn unsatisfied_range_length(value: &str) -> Result<u64, &'static str> {
    let invalid = "invalid unsatisfied media range";
    let (unit, rest) = value.trim().split_once(' ').ok_or(invalid)?;
    if !unit.eq_ignore_ascii_case("bytes") {
        return Err(invalid);
    }
    rest.strip_prefix("*/")
        .ok_or(invalid)?
        .parse()
        .map_err(|_| invalid)
}

// Keep the private HTTP exception in sync with WebDavConfig.canSendCredentials.
// Match literal addresses and local names only. Never infer trust from DNS.
fn local_media_host(host: &str) -> bool {
    use std::net::IpAddr;
    let host = host.strip_suffix('.').unwrap_or(host);
    if host == "localhost" || host.ends_with(".local") {
        return true;
    }
    let address = host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host);
    match address.parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => ip.is_loopback() || ip.is_private() || ip.is_link_local(),
        Ok(IpAddr::V6(ip)) => {
            ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local()
        }
        Err(_) => false,
    }
}

fn credential_header(key: &str) -> bool {
    let name = key.to_ascii_lowercase();
    matches!(
        name.as_str(),
        "authorization" | "proxy-authorization" | "cookie" | "x-api-key"
    ) || name.starts_with("x-goog-")
        || name.ends_with("-token")
}

/// Match the app's credential boundary. The default client follows redirects
/// automatically and cannot know which additional headers belong to a module.
fn fetch_range(
    agent: &ureq::Agent,
    url: &str,
    headers: &HashMap<String, String>,
    range: &str,
    state: &FetchState,
    generation: u64,
) -> Result<ureq::Response, String> {
    let mut target = agent
        .get(url)
        .request_url()
        .map_err(|_| "invalid media URL")?
        .as_url()
        .clone();
    let deadline = Instant::now() + HTTP_TIMEOUT;
    let mut same_origin = true;
    let private_headers = headers.keys().any(|key| credential_header(key));
    for _ in 0..=5 {
        if state.cancelled(generation) {
            return Err("media fetch cancelled".into());
        }
        if !matches!(target.scheme(), "https" | "http")
            || !target.username().is_empty()
            || target.password().is_some()
            || target.port() == Some(0)
        {
            return Err("unsupported media URL".into());
        }
        if Instant::now() >= deadline {
            return Err("media timeout".into());
        }
        let credentials = private_headers
            || target.query_pairs().any(|(key, _)| {
                matches!(
                    key.to_ascii_lowercase().as_str(),
                    "api_key" | "apikey" | "access_token" | "token"
                )
            });
        if credentials
            && target.scheme() == "http"
            && !target.host_str().is_some_and(local_media_host)
        {
            return Err("media credentials require HTTPS".into());
        }
        let mut req = agent
            .request_url("GET", &target)
            .set("Range", range)
            .set("Accept-Encoding", "identity");
        for (key, value) in headers {
            let name = key.to_ascii_lowercase();
            // The reader owns the byte range, framing and destination.
            if matches!(
                name.as_str(),
                "host"
                    | "range"
                    | "if-range"
                    | "accept-encoding"
                    | "content-length"
                    | "transfer-encoding"
                    | "connection"
                    | "upgrade"
                    | "proxy-authorization"
            ) {
                continue;
            }
            if !same_origin && !matches!(name.as_str(), "accept" | "accept-language" | "user-agent")
            {
                continue;
            }
            req = req.set(key, value);
        }
        let response = match req.call() {
            Ok(r) if matches!(r.status(), 301 | 302 | 303 | 307 | 308) => r,
            Ok(r) | Err(ureq::Error::Status(416, r)) => return Ok(r),
            Err(ureq::Error::Status(status, _)) => return Err(format!("media HTTP {status}")),
            // Transport's full Display includes the source URL and its query.
            Err(ureq::Error::Transport(e)) => {
                return Err(format!("media network error: {:?}", e.kind()))
            }
        };
        let next = response
            .header("location")
            .and_then(|location| target.join(location).ok())
            .ok_or("invalid media redirect")?;
        if target.scheme() == "https" && next.scheme() != "https" {
            return Err("insecure media redirect refused".into());
        }
        if next.origin() != target.origin() {
            if credentials {
                return Err("credentialed media redirect refused".into());
            }
            same_origin = false;
        }
        target = next;
    }
    Err("too many media redirects".into())
}

pub(super) fn fetch_loop(
    url: String,
    headers: HashMap<String, String>,
    state: Arc<FetchState>,
    from: u64,
    generation: u64,
) {
    let result = (|| -> Result<(), String> {
        // A 200 response can last a whole song. Backpressure while paused or
        // buffered must not count against the timeout of the next socket read.
        let agent = ureq::AgentBuilder::new()
            .redirects(0)
            .timeout_connect(HTTP_TIMEOUT)
            .timeout_read(HTTP_TIMEOUT)
            .timeout_write(HTTP_TIMEOUT)
            .build();
        let mut pos = from;
        loop {
            if state.cancelled(generation) {
                return Ok(());
            }
            let known_total = lock_buf(&state.buffer).total_len;
            if known_total.is_some_and(|t| pos >= t) {
                return Ok(());
            }
            let end = pos
                .saturating_add(HTTP_CHUNK - 1)
                .min(known_total.map_or(u64::MAX, |size| size.saturating_sub(1)));
            let range = format!("bytes={pos}-{end}");
            let response = fetch_range(&agent, &url, &headers, &range, &state, generation)?;
            if state.cancelled(generation) {
                return Ok(());
            }
            if response.status() == 416 {
                // A probe past EOF is normal, a missing range inside the file is not.
                let total = response
                    .header("content-range")
                    .map(unsatisfied_range_length)
                    .transpose()?;
                if known_total.is_some_and(|size| pos < size)
                    || total.is_some_and(|size| pos < size)
                {
                    return Err("media ended before its declared length".into());
                }
                if pos > from && total.is_some_and(|size| size != pos) {
                    return Err("media length changed between requests".into());
                }
                if let Some(total) = total {
                    lock_buf(&state.buffer).total_len = Some(total);
                }
                return Ok(());
            }

            let content_len = response
                .header("content-length")
                .map(|v| v.parse::<u64>().map_err(|_| "invalid media Content-Length"))
                .transpose()?;
            let full_body = response.status() == 200;
            let (expected, total) = match response.status() {
                200 => (content_len.or(known_total), content_len),
                206 => {
                    let (len, total) =
                        partial_response_range(response.header("content-range"), pos)
                            .ok_or("invalid media Content-Range")?;
                    if content_len.is_some_and(|size| size != len) {
                        return Err("media range length mismatch".into());
                    }
                    if known_total.is_some_and(|size| len > size.saturating_sub(pos)) {
                        return Err("media range exceeds known length".into());
                    }
                    (Some(len), total)
                }
                status => return Err(format!("unexpected media HTTP status {status}")),
            };
            {
                let mut buf = lock_buf(&state.buffer);
                if state.cancelled(generation) {
                    return Ok(());
                }
                if let Some(tag) = response
                    .header("etag")
                    .filter(|s| s.starts_with('"') && s.ends_with('"'))
                {
                    if buf.etag.as_deref().is_some_and(|previous| previous != tag) {
                        return Err("media changed between requests".into());
                    }
                    buf.etag.get_or_insert_with(|| tag.to_owned());
                }
                if let Some(total) = total {
                    if known_total.is_some_and(|size| size != total)
                        || (pos > from && total < pos)
                    {
                        return Err("media length changed between requests".into());
                    }
                    buf.total_len = Some(total);
                }
            }

            let mut reader = response.into_reader();
            let mut chunk = [0u8; 64 * 1024];
            let mut got: u64 = 0;
            loop {
                if state.cancelled(generation) {
                    return Ok(());
                }
                let n = reader
                    .read(&mut chunk)
                    .map_err(|e| format!("media read: {:?}", e.kind()))?;
                if n == 0 {
                    break;
                }
                let previous = got;
                got = got
                    .checked_add(n as u64)
                    .ok_or("media response too large")?;
                if expected.is_some_and(|len| got > len) {
                    return Err("overlong media response".into());
                }
                // A server may ignore Range and return the whole file after a seek.
                let skip = if full_body {
                    pos.saturating_sub(previous).min(n as u64) as usize
                } else {
                    0
                };
                if skip == n {
                    continue;
                }
                {
                    let mut buf = lock_buf(&state.buffer);
                    if state.cancelled(generation) {
                        return Ok(());
                    }
                    buf.data.extend_from_slice(&chunk[skip..n]);
                    state.cond.notify_all();
                }
                loop {
                    if state.cancelled(generation) {
                        return Ok(());
                    }
                    let buffered = lock_buf(&state.buffer).loaded();
                    if buffered < 32 * 1024 * 1024 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
            if expected.is_some_and(|len| got != len) {
                return Err("incomplete media response".into());
            }
            if full_body {
                // A 206 can deliver bytes without declaring a total. If a
                // subsequent request falls back to 200 without Content-Length,
                // the complete body must still cover the ranges we received.
                // A first request seeking past EOF is allowed to see no data.
                if pos > from && got < pos {
                    return Err("media length changed between requests".into());
                }
                let mut buf = lock_buf(&state.buffer);
                if !state.cancelled(generation) {
                    buf.total_len = Some(got);
                }
                return Ok(());
            }
            pos = pos.checked_add(got).ok_or("media offset overflow")?;
        }
    })();

    let mut buf = lock_buf(&state.buffer);
    if state.cancelled(generation) {
        return;
    }
    if let Err(e) = result {
        log::error!("HttpMediaSource fetch failed: {e}");
        buf.fetch_error = Some(e);
    }
    buf.fetch_dead = true;
    state.cond.notify_all();
}

impl Read for HttpMediaSource {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let mut buf = lock_buf(&self.state.buffer);
        loop {
            if let Some(err) = &buf.fetch_error {
                if buf.loaded() == 0 {
                    // Retrying this failed worker cannot bring back the network.
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::ConnectionAborted,
                        err.clone(),
                    ));
                }
                // Serve what remains before surfacing the failure.
            }
            if let Some(offset) = buf.cursor() {
                let available = buf.data.len().saturating_sub(offset);
                if available > 0 {
                    let take = out.len().min(available);
                    out[..take].copy_from_slice(&buf.data[offset..offset + take]);
                    buf.read_pos += take as u64;
                    // Keep 4 MiB behind for seeks, but compact in chunks. Moving
                    // up to 32 MiB on every small decoder read stalls playback.
                    const KEEP_BEHIND: usize = 4 * 1024 * 1024;
                    let consumed = buf
                        .read_pos
                        .saturating_sub(buf.start)
                        .min(buf.data.len() as u64) as usize;
                    if consumed >= KEEP_BEHIND + HTTP_CHUNK as usize {
                        let cut = consumed - KEEP_BEHIND;
                        buf.data.drain(..cut);
                        buf.start += cut as u64;
                    }
                    return Ok(take);
                }
            }
            if buf.fetch_dead {
                return Ok(0); // clean EOF
            }
            buf = self.state.cond.wait(buf).unwrap_or_else(|e| e.into_inner());
        }
    }
}

impl Seek for HttpMediaSource {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        let mut buf = lock_buf(&self.state.buffer);
        let target = match pos {
            SeekFrom::Start(offset) => Some(offset),
            SeekFrom::Current(delta) => buf.read_pos.checked_add_signed(delta),
            SeekFrom::End(delta) => buf
                .total_len
                .ok_or_else(|| std::io::Error::other("seek from end with unknown length"))?
                .checked_add_signed(delta),
        }
        .ok_or_else(|| std::io::Error::other("invalid media seek"))?;

        // MP4 probe commonly seeks to the moov atom past the first range, or
        // back into bytes already dropped by KEEP_BEHIND. Either side of the
        // window needs a fresh ranged fetch — and `read_pos` must move with
        // `start` or the next read underflows.
        if target < buf.start || target > buf.end() {
            self.state.kill.store(true, Ordering::SeqCst);
            drop(buf);
            if let Some(handle) = lock_handle(&self.fetcher).take() {
                let _ = handle.join();
            }
            self.spawn_fetch(target)?;
        } else {
            buf.read_pos = target;
        }
        Ok(target)
    }
}

impl MediaSource for HttpMediaSource {
    fn is_seekable(&self) -> bool {
        true
    }

    fn byte_len(&self) -> Option<u64> {
        lock_buf(&self.state.buffer).total_len
    }
}

impl Drop for HttpMediaSource {
    fn drop(&mut self) {
        self.state.kill.store(true, Ordering::SeqCst);
        self.state.cond.notify_all();
        if let Some(handle) = lock_handle(&self.fetcher).take() {
            let _ = handle.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;

    fn serve(listener: &TcpListener, response: &str) -> String {
        listener.set_nonblocking(true).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut socket = loop {
            match listener.accept() {
                Ok((socket, _)) => break socket,
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                {
                    std::thread::sleep(Duration::from_millis(2));
                }
                Err(e) => panic!("missing media request: {e}"),
            }
        };
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut request = String::new();
        let mut reader = BufReader::new(&socket);
        while reader.read_line(&mut request).unwrap() > 0 && !request.ends_with("\r\n\r\n") {}
        socket.write_all(response.as_bytes()).unwrap();
        request.to_ascii_lowercase()
    }

    fn fetch_responses(from: u64, responses: &[(&str, &str)]) -> StreamBuffer {
        fetch_with_known_length(from, None, responses)
    }

    fn fetch_with_known_length(
        from: u64,
        known_total: Option<u64>,
        responses: &[(&str, &str)],
    ) -> StreamBuffer {
        fetch_with_headers(from, known_total, responses, HashMap::new()).0
    }

    fn fetch_with_headers(
        from: u64,
        known_total: Option<u64>,
        responses: &[(&str, &str)],
        headers: HashMap<String, String>,
    ) -> (StreamBuffer, Vec<String>) {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let url = format!("http://{}/media", listener.local_addr().unwrap());
        let state = Arc::new(FetchState {
            buffer: Mutex::new(StreamBuffer {
                data: vec![],
                start: from,
                read_pos: from,
                total_len: known_total,
                etag: None,
                fetch_dead: false,
                fetch_error: None,
            }),
            cond: Condvar::new(),
            generation: AtomicU64::new(1),
            kill: AtomicBool::new(false),
        });
        let requests = std::thread::scope(|scope| {
            let server = scope.spawn(move || {
                let mut requests = Vec::new();
                for (range_start, response) in responses {
                    let request = serve(&listener, response);
                    assert!(request.contains(&format!("range: bytes={range_start}-")));
                    requests.push(request);
                }
                requests
            });
            fetch_loop(url, headers, state.clone(), from, 1);
            server.join().unwrap()
        });
        let buf = Arc::try_unwrap(state)
            .ok()
            .unwrap()
            .buffer
            .into_inner()
            .unwrap();
        (buf, requests)
    }

    #[test]
    fn range_restart_does_not_duplicate_a_late_tail() {
        let mut buf = StreamBuffer {
            data: b"abcd".to_vec(),
            start: 0,
            read_pos: 0,
            total_len: Some(6),
            etag: Some("first".into()),
            fetch_dead: true,
            fetch_error: Some("old failure".into()),
        };
        buf.restart(2);
        buf.data.extend_from_slice(b"cdef");
        assert_eq!(buf.end(), 6);
        assert_eq!(buf.loaded(), 4);
        assert_eq!(buf.cursor(), Some(0));
        assert_eq!(buf.etag.as_deref(), Some("first"));
        assert!(!buf.fetch_dead && buf.fetch_error.is_none());
    }

    #[test]
    fn same_origin_redirect_preserves_access_and_reader_controls_the_range() {
        let (buf, requests) = fetch_with_headers(0, None, &[
            ("0", "HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"),
            ("0", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc")
        ], HashMap::from([
            ("Authorization".into(), "test-only".into()),
            ("rAnGe".into(), "bytes=8-9".into()),
            ("Accept-Encoding".into(), "gzip".into()),
        ]));
        assert_eq!(buf.fetch_error, None);
        assert_eq!(buf.data, b"abc");
        assert!(requests[1].starts_with("get /final "));
        for req in requests {
            assert!(req.contains("authorization: test-only\r\n"));
            assert!(req.contains("accept-encoding: identity\r\n"));
            assert_eq!(req.matches("range: ").count(), 1);
        }
    }

    #[test]
    fn public_cdn_redirect_keeps_the_range_but_drops_provider_headers() {
        let cdn = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let redirect = format!(
            "HTTP/1.1 302 Found\r\nLocation: http://{}/final\r\nContent-Length: 0\r\n\r\n",
            cdn.local_addr().unwrap()
        );
        std::thread::scope(|scope| {
            let server =
                scope.spawn(|| serve(&cdn, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"));
            let (buf, _) = fetch_with_headers(
                0,
                None,
                &[("0", &redirect)],
                HashMap::from([
                    ("Referer".into(), "https://provider.invalid/private".into()),
                    ("X-Provider".into(), "opaque".into()),
                ]),
            );
            assert_eq!(buf.fetch_error, None);
            assert_eq!(buf.data, b"abc");
            let request = server.join().unwrap();
            assert!(request.contains("range: bytes=0-"));
            assert!(!request.contains("referer:") && !request.contains("x-provider:"));
        });
    }

    #[test]
    fn credentials_stay_on_the_original_port() {
        let other = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let redirect = format!("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://{}/final\r\nContent-Length: 0\r\n\r\n", other.local_addr().unwrap());
        for key in [
            "Authorization",
            "cOokiE",
            "X-Goog-Visitor-Id",
            "x-api-key",
            "X-Session-Token",
        ] {
            let (buf, _) = fetch_with_headers(
                0,
                None,
                &[("0", &redirect)],
                HashMap::from([(key.into(), "test-only".into())]),
            );
            assert_eq!(
                buf.fetch_error.as_deref(),
                Some("credentialed media redirect refused")
            );
            assert!(buf.data.is_empty());
        }
        other.set_nonblocking(true).unwrap();
        assert_eq!(
            other.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn private_http_exception_matches_local_media_libraries() {
        for host in [
            "localhost",
            "nas.local.",
            "10.0.0.1",
            "172.31.4.5",
            "192.168.1.1",
            "169.254.1.2",
            "127.0.0.1",
            "[::1]",
            "[fd00::1]",
            "[fe80::1]",
        ] {
            assert!(local_media_host(host), "{host}");
        }
        for host in [
            "localhost.invalid",
            "nas.local.invalid",
            "192.168.1.1.invalid",
            "172.32.1.1",
            "203.0.113.1",
            "[2001:db8::1]",
        ] {
            assert!(!local_media_host(host), "{host}");
        }
    }

    #[test]
    fn impossible_or_contradictory_range_lengths_are_rejected_before_append() {
        assert!(partial_response_range(Some("bytes 0-1048576/*"), 0).is_none());
        assert!(partial_response_range(Some("bytes 1-18446744073709551615/*"), 1).is_none());
        assert!(partial_response_range(Some("bytes 3-2/8"), 3).is_none());
        let buf = fetch_responses(2, &[("2", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-5/6\r\nContent-Length: 2\r\n\r\ncd")]);
        assert!(buf.fetch_error.is_some());
        assert!(buf.data.is_empty());
    }

    #[test]
    fn a_range_failure_must_agree_with_the_eof_position() {
        let response = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */6\r\nContent-Length: 0\r\n\r\n";
        assert!(fetch_responses(3, &[("3", response)]).fetch_error.is_some());
        let eof = fetch_responses(6, &[("6", response)]);
        assert_eq!(eof.fetch_error, None);
        assert_eq!(eof.total_len, Some(6));
    }

    #[test]
    fn changed_media_with_the_same_length_is_not_spliced_into_the_buffer() {
        let buf = fetch_responses(0, &[
            ("0", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-2/6\r\nContent-Length: 3\r\nETag: \"one\"\r\n\r\nabc"),
            ("3", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 3-5/6\r\nContent-Length: 3\r\nETag: \"two\"\r\n\r\ndef"),
        ]);
        assert_eq!(
            buf.fetch_error.as_deref(),
            Some("media changed between requests")
        );
        assert_eq!(buf.data, b"abc");
    }

    #[test]
    fn short_partial_ranges_continue_until_the_declared_end() {
        let buf = fetch_responses(0, &[
            ("0", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-2/6\r\nContent-Length: 3\r\n\r\nabc"),
            ("3", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 3-5/6\r\nContent-Length: 3\r\n\r\ndef")
        ]);
        assert_eq!(buf.fetch_error, None);
        assert_eq!(buf.data, b"abcdef");
        assert_eq!(buf.total_len, Some(6));
    }

    #[test]
    fn seek_uses_only_the_requested_suffix_of_an_unranged_response() {
        let buf = fetch_responses(
            3,
            &[("3", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabcdef")],
        );
        assert_eq!(buf.fetch_error, None);
        assert_eq!(buf.data, b"def");
        assert_eq!(buf.total_len, Some(6));
    }

    #[test]
    fn truncated_or_misaligned_range_is_recorded_as_a_failure() {
        let buf = fetch_responses(2, &[("2", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-5/6\r\nConnection: close\r\n\r\ncd")]);
        assert!(buf.fetch_error.is_some());
        assert_eq!(buf.data, b"cd");
        assert!(partial_response_range(Some("bytes 0-3/6"), 2).is_none());
    }

    #[test]
    fn a_full_response_cannot_shorten_the_previously_reported_timeline() {
        let buf = fetch_with_known_length(
            3,
            Some(9),
            &[("3", "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabcdef")],
        );
        assert!(buf.fetch_error.is_some());
        assert_eq!(buf.total_len, Some(9));
        let buf = fetch_with_known_length(3, Some(9), &[("3", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 3-5/6\r\nContent-Length: 3\r\n\r\ndef")]);
        assert!(buf.fetch_error.is_some());
        assert!(buf.data.is_empty());
    }

    #[test]
    fn wildcard_ranges_cannot_be_followed_by_a_shorter_full_body() {
        let first = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-2/*\r\nContent-Length: 3\r\nConnection: close\r\n\r\nabc";
        for short in [
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nab",
            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nab",
        ] {
            let buf = fetch_responses(0, &[("0", first), ("3", short)]);
            assert_eq!(
                buf.fetch_error.as_deref(),
                Some("media length changed between requests")
            );
            assert_eq!(buf.total_len, None);
            assert_eq!(buf.data, b"abc");
        }

        let full = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabcdef";
        let buf = fetch_responses(0, &[("0", first), ("3", full)]);
        assert_eq!(buf.fetch_error, None);
        assert_eq!(buf.total_len, Some(6));
        assert_eq!(buf.data, b"abcdef");
        let past_end = fetch_responses(10, &[("10", full)]);
        assert_eq!(past_end.fetch_error, None);
        assert_eq!(past_end.total_len, Some(6));
        assert!(past_end.data.is_empty());
    }

    #[test]
    fn wildcard_ranges_respect_the_previously_reported_timeline() {
        let buf = fetch_with_known_length(3, Some(9), &[
            ("3", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 3-5/*\r\nContent-Length: 3\r\n\r\ndef"),
            ("6", "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */6\r\nContent-Length: 0\r\n\r\n"),
        ]);
        assert!(buf.fetch_error.is_some());
        assert_eq!(buf.data, b"def");
        let buf = fetch_with_known_length(3, Some(6), &[("3", "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 3-6/*\r\nContent-Length: 4\r\n\r\ndefg")]);
        assert!(buf.fetch_error.is_some());
        assert!(buf.data.is_empty());
    }
}
