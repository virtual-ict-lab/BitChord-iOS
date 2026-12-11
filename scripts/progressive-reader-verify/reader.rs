extern crate self as symphonia;
pub mod core { pub use symphonia_core::io; }
#[path = "../../native-core/src/decode/growing_file.rs"]
mod growing_file;

fn main() {
    use std::io::{Read, Write};
    let path = std::env::args().nth(1).expect("source path");
    let mut reader = growing_file::GrowingFile::open(&path).unwrap();
    let mut initial = [0u8; 3];
    reader.read_exact(&mut initial).unwrap();
    assert_eq!(initial, [1, 2, 3]);
    // Synchronize with Swift before the blocking read, without sleep-based setup.
    println!("READY");
    std::io::stdout().flush().unwrap();
    let result = reader.read(&mut [0u8; 1]);
    assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::ConnectionAborted);
}
