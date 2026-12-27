//! A file still being written by a download, read as it grows.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use symphonia::core::io::MediaSource;

#[derive(Debug)]
struct IncompleteDownload;

impl std::fmt::Display for IncompleteDownload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("incomplete audio download")
    }
}

impl std::error::Error for IncompleteDownload {}

/// A file that is still being appended to — sibling `{path}.grow` is created
/// when the first chunk lands, `{path}.complete` when the last range arrives.
/// `{path}.len` holds googlevideo `clen`.
///
/// itag-18 is faststart (moov in the first megabyte). Reporting the full
/// `clen` as a seekable length makes Symphonia's ISOMP4 demuxer seek to the
/// end before probe returns — playback waits for the whole download, which is
/// the opposite of upstream ExoPlayer (start after ~500 ms of buffer). While
/// the file is growing we look like a progressive stream: not seekable, no
/// byte length, reads wait at EOF until `.complete`.
pub(super) struct GrowingFile {
    pub(super) file: File,
    pub(super) path: PathBuf,
    pub(super) declared_len: Option<u64>,
    /// Playback waits for bytes that have not arrived yet. Analysis must not:
    /// a plan that blocks until `.complete` runs at the end of the song, which
    /// is after the blend it was supposed to schedule.
    pub(super) block: bool,
}

impl GrowingFile {
    // The writer publishes .failed before .complete on a terminal error.
    // Route failed downloads through open_mode so they cannot reopen as ordinary files.
    pub(super) fn needs_progressive_reader(path: &str) -> bool {
        Self::is_growing(path)
            || Path::new(&format!("{path}.failed")).exists()
            || (Path::new(&format!("{path}.grow")).exists()
                && Self::declared_length(path).is_some_and(|declared| {
                    std::fs::metadata(path).is_ok_and(|file| file.len() != declared)
                }))
    }

    fn reject_failed(path: &Path) -> std::io::Result<()> {
        if Path::new(&format!("{}.failed", path.display())).exists() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                IncompleteDownload,
            ));
        }
        Ok(())
    }

    pub(super) fn is_terminal_read_error(error: &std::io::Error) -> bool {
        // A single timeout already waited 120 s. The demuxer's damaged-packet
        // retries cannot fix a missing file or a timed-out download.
        matches!(
            error.kind(),
            std::io::ErrorKind::ConnectionAborted
                | std::io::ErrorKind::TimedOut
                | std::io::ErrorKind::NotFound
        ) || error
            .get_ref()
            .is_some_and(|cause| cause.is::<IncompleteDownload>())
    }

    pub(super) fn is_growing(path: &str) -> bool {
        Path::new(&format!("{path}.grow")).exists()
            && !Path::new(&format!("{path}.complete")).exists()
    }

    pub(super) fn open(path: &str) -> std::io::Result<Self> {
        Self::open_mode(path, true)
    }

    fn declared_length(path: &str) -> Option<u64> {
        // A decimal u64 fits in 20 bytes. Never read an arbitrary sidecar in full.
        let mut value = String::new();
        File::open(format!("{path}.len"))
            .ok()?
            .take(32)
            .read_to_string(&mut value)
            .ok()?;
        if value.len() == 32 {
            return None;
        }
        value.trim().parse().ok().filter(|n| *n > 0)
    }

    pub(super) fn open_mode(path: &str, block: bool) -> std::io::Result<Self> {
        Self::reject_failed(Path::new(path))?;
        let reader = Self {
            file: File::open(path)?,
            path: PathBuf::from(path),
            declared_len: Self::declared_length(path),
            block,
        };
        if reader.is_complete() {
            reader.check_completion()?;
        }
        Ok(reader)
    }

    fn check_completion(&self) -> std::io::Result<u64> {
        Self::reject_failed(&self.path)?;
        // A replacement can publish its own completion marker before our
        // first EOF. Validate the descriptor even without a declared length.
        let len = self.current_len()?;
        if self.declared_len.is_some_and(|expected| len != expected) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                IncompleteDownload,
            ));
        }
        Ok(len)
    }

    fn current_len(&self) -> std::io::Result<u64> {
        // A replacement at the same path must never satisfy a read on the old
        // descriptor. Otherwise the stalled reader spins at EOF indefinitely.
        let opened = self.file.metadata()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            let published = std::fs::metadata(&self.path)?;
            if (opened.dev(), opened.ino()) != (published.dev(), published.ino()) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionAborted,
                    "download replaced",
                ));
            }
        }
        Ok(opened.len())
    }

    pub(super) fn is_complete(&self) -> bool {
        Path::new(&format!("{}.complete", self.path.display())).exists()
    }

    pub(super) fn wait_for_len(&self, needed: u64) -> std::io::Result<()> {
        let deadline = Instant::now() + Duration::from_secs(120);
        loop {
            // The transport may replace a stalled progressive stream while the
            // mixer is waiting here. Release the reader so queued stop/load can run.
            if Path::new(&format!("{}.playback-cancelled", self.path.display())).exists() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionAborted,
                    "playback reader cancelled",
                ));
            }
            let complete = self.is_complete();
            let len = if complete {
                self.check_completion()?
            } else {
                self.current_len()?
            };
            if len >= needed {
                return Ok(());
            }
            Self::reject_failed(&self.path)?;
            if complete {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::UnexpectedEof,
                    "growing file ended short",
                ));
            }
            if Instant::now() >= deadline {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "timed out waiting for download",
                ));
            }
            std::thread::sleep(Duration::from_millis(8));
        }
    }
}

impl Read for GrowingFile {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        loop {
            let n = self.file.read(buf)?;
            if n > 0 {
                return Ok(n);
            }
            if self.is_complete() {
                // The last range can land between the first read and publication
                // of .complete. Read it before reporting a healthy EOF.
                self.check_completion()?;
                return self.file.read(buf);
            }
            Self::reject_failed(&self.path)?;
            if !self.block {
                return Ok(0);
            }
            let pos = self.file.stream_position()?;
            if let Err(error) = self.wait_for_len(pos + 1) {
                // .complete may arrive after EOF was observed but before the
                // wait began. Read must report that clean end as zero bytes.
                if error.kind() == std::io::ErrorKind::UnexpectedEof {
                    return Ok(0);
                }
                return Err(error);
            }
        }
    }
}

impl Seek for GrowingFile {
    fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
        // End(0) is how much is on disk now, never the eventual declared length.
        let on_disk = self.file.metadata()?.len();
        let target = match pos {
            SeekFrom::Start(offset) => Some(offset),
            SeekFrom::Current(delta) => self.file.stream_position()?.checked_add_signed(delta),
            SeekFrom::End(delta) => on_disk.checked_add_signed(delta),
        }
        .filter(|&offset| offset <= i64::MAX as u64)
        .ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid download seek")
        })?;
        if self.block {
            self.wait_for_len(target)?;
        } else if !self.is_complete() && target > on_disk {
            return Err(std::io::Error::new(
                std::io::ErrorKind::UnexpectedEof,
                "analysis read stopped at the bytes downloaded so far",
            ));
        }
        self.file.seek(SeekFrom::Start(target))
    }
}

impl MediaSource for GrowingFile {
    fn is_seekable(&self) -> bool {
        self.is_complete()
    }

    fn byte_len(&self) -> Option<u64> {
        if self.is_complete() {
            return self
                .file
                .metadata()
                .ok()
                .map(|m| m.len())
                .or(self.declared_len);
        }
        // Unknown length until the last range lands — sequential probe of the
        // first megabyte (moov) is enough to start, and Read waits for more.
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::io::ErrorKind;

    fn path(name: &str) -> String {
        std::env::temp_dir()
            .join(format!("bitchord-reader-{name}-{}", std::process::id()))
            .to_str()
            .unwrap()
            .to_owned()
    }

    #[test]
    fn a_completion_marker_cannot_hide_a_short_download() {
        let path = path("truncated");
        fs::write(&path, b"a").unwrap();
        fs::write(format!("{path}.grow"), []).unwrap();
        fs::write(format!("{path}.len"), b"3").unwrap();
        let mut reader = GrowingFile::open(&path).unwrap();
        assert_eq!(reader.byte_len(), None);
        fs::write(format!("{path}.complete"), []).unwrap();
        let mut bytes = vec![];
        let error = reader.read_to_end(&mut bytes).unwrap_err();
        assert_eq!(bytes, b"a");
        assert!(GrowingFile::is_terminal_read_error(&error));
        assert!(GrowingFile::needs_progressive_reader(&path));
        assert_eq!(
            GrowingFile::open(&path).err().unwrap().kind(),
            ErrorKind::InvalidData
        );
        drop(reader);
        fs::write(&path, b"abc").unwrap();
        assert!(!GrowingFile::needs_progressive_reader(&path));
        for suffix in ["", ".grow", ".len", ".complete"] {
            fs::remove_file(format!("{path}{suffix}")).unwrap();
        }
    }

    #[test]
    fn invalid_seeks_fail_before_waiting_and_keep_the_position() {
        let path = path("seek");
        fs::write(&path, b"abc").unwrap();
        let mut reader = GrowingFile::open(&path).unwrap();
        assert_eq!(reader.seek(SeekFrom::End(-1)).unwrap(), 2);
        for target in [
            SeekFrom::Start(u64::MAX),
            SeekFrom::Current(i64::MAX),
            SeekFrom::End(i64::MAX),
            SeekFrom::Current(-3),
        ] {
            assert_eq!(
                reader.seek(target).unwrap_err().kind(),
                ErrorKind::InvalidInput
            );
            assert_eq!(reader.stream_position().unwrap(), 2);
        }
        assert!(GrowingFile::is_terminal_read_error(&std::io::Error::from(
            ErrorKind::TimedOut
        )));
        drop(reader);
        fs::remove_file(path).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_replacement_cannot_complete_the_original_reader_at_eof() {
        let path = path("replaced-complete");
        fs::write(&path, b"old").unwrap();
        let mut reader = GrowingFile::open(&path).unwrap();
        reader.read_exact(&mut [0; 3]).unwrap();
        fs::remove_file(&path).unwrap();
        fs::write(&path, b"new").unwrap();
        fs::write(format!("{path}.complete"), []).unwrap();
        assert_eq!(
            reader.read(&mut [0]).unwrap_err().kind(),
            ErrorKind::ConnectionAborted
        );
        fs::remove_file(format!("{path}.complete")).unwrap();
        fs::remove_file(path).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_new_file_at_the_same_path_cannot_satisfy_pending_reads() {
        let path = path("replaced");
        fs::write(&path, []).unwrap();
        let reader = GrowingFile::open(&path).unwrap();
        fs::remove_file(&path).unwrap();
        fs::write(&path, b"replacement").unwrap();
        assert_eq!(
            reader.wait_for_len(1).unwrap_err().kind(),
            ErrorKind::ConnectionAborted
        );
        fs::remove_file(path).unwrap();
    }
}
