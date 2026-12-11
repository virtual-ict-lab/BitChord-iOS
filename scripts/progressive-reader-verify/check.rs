// Compile the production reader against its real MediaSource dependency,
// without requiring the Apple output engine, models or native codecs.
extern crate self as symphonia;
pub mod core { pub use symphonia_core::io; }
#[path = "../../native-core/src/decode/growing_file.rs"]
mod growing_file;

#[test]
fn a_stalled_reader_blocks_queued_transport_until_cancelled() {
    use std::{fs, io::Read, sync::mpsc, time::Duration};
    let dir = std::env::temp_dir().join(format!("bitchord-reader-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("stream");
    fs::write(&path, []).unwrap();
    let marker = format!("{}.playback-cancelled", path.display());
    let _ = fs::remove_file(&marker);
    let mut reader = growing_file::GrowingFile::open(path.to_str().unwrap()).unwrap();
    let (started, ready) = mpsc::channel();
    let (sent, received) = mpsc::channel();
    let task = std::thread::spawn(move || {
        started.send(()).unwrap();
        let result = reader.read(&mut [0u8; 1]);
        // The production mixer also processes its next command after read returns.
        sent.send(result).unwrap();
    });
    ready.recv().unwrap();
    assert!(received.recv_timeout(Duration::from_millis(100)).is_err());
    fs::write(&marker, []).unwrap();
    let result = received.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::ConnectionAborted);
    task.join().unwrap();
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn failed_tail_is_an_error_even_after_the_writer_marks_it_complete() {
    use std::{fs, io::{Read, ErrorKind}};
    let dir = std::env::temp_dir().join(format!("bitchord-failed-tail-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("stream");
    let path = path.to_str().unwrap();
    fs::write(path, b"prefix").unwrap();
    fs::write(format!("{path}.grow"), []).unwrap();
    let mut reader = growing_file::GrowingFile::open(path).unwrap();
    let mut prefix = [0; 6];
    reader.read_exact(&mut prefix).unwrap();
    fs::write(format!("{path}.failed"), []).unwrap();
    fs::write(format!("{path}.complete"), []).unwrap();
    let tail = reader.read(&mut [0]);
    let select_progressive = growing_file::GrowingFile::needs_progressive_reader(path);
    let reopen = growing_file::GrowingFile::open(path);
    fs::remove_dir_all(dir).unwrap();
    let tail = tail.unwrap_err();
    assert_eq!(tail.kind(), ErrorKind::InvalidData);
    assert!(growing_file::GrowingFile::is_terminal_read_error(&tail));
    assert!(!growing_file::GrowingFile::is_terminal_read_error(&std::io::Error::from(ErrorKind::InvalidData)));
    assert!(select_progressive, "a failed partial file must never take the ordinary file path");
    assert_eq!(reopen.err().unwrap().kind(), ErrorKind::InvalidData);
}

#[test]
fn healthy_download_reads_its_last_range_and_reopens_normally() {
    use std::{fs, io::{Read, Write}};
    let dir = std::env::temp_dir().join(format!("bitchord-healthy-tail-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let file = dir.join("stream");
    let path = file.to_str().unwrap();
    fs::write(path, b"a").unwrap();
    fs::write(format!("{path}.grow"), []).unwrap();
    let mut reader = growing_file::GrowingFile::open(path).unwrap();
    let mut first = [0; 1];
    reader.read_exact(&mut first).unwrap();
    assert_eq!(first, [b'a']);
    assert_eq!(reader.read(&mut []).unwrap(), 0);
    fs::OpenOptions::new().append(true).open(path).unwrap().write_all(b"bc").unwrap();
    fs::write(format!("{path}.complete"), []).unwrap();
    let mut tail = Vec::new();
    reader.read_to_end(&mut tail).unwrap();
    assert_eq!(tail, b"bc");
    assert!(!growing_file::GrowingFile::needs_progressive_reader(path));
    drop(reader);
    fs::remove_dir_all(dir).unwrap();
}
