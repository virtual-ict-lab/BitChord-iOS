use super::*;

// schedstat measures only this mixer's CPU time, even when other tests are busy.
fn cpu_time(stat: &std::path::Path) -> Duration {
    let stat = std::fs::read_to_string(stat).unwrap();
    Duration::from_nanos(stat.split_whitespace().next().unwrap().parse().unwrap())
}

#[test]
fn a_full_output_ring_below_the_target_waits_and_refills() {
    let rate = 44_100;
    let path = std::env::temp_dir().join(format!("bitchord-cpu-wait-{}.wav", std::process::id()));
    test_wav(&path, 4.0, 440.0);
    let (producer, mut consumer) = rtrb::RingBuffer::new(rate * 2);
    let (commands, receiver) = crossbeam_channel::unbounded();
    let (stat_sender, stat_receiver) = crossbeam_channel::bounded(1);
    let buffered = Arc::new(AtomicU64::new(0));
    let shutdown = Arc::new(AtomicBool::new(false));
    let bail = Arc::new(AtomicBool::new(false));
    let worker = std::thread::spawn({
        let (buffered, shutdown, bail) = (buffered.clone(), shutdown.clone(), bail.clone());
        move || {
            let task = std::fs::canonicalize("/proc/thread-self").unwrap();
            stat_sender.send(task.join("schedstat")).unwrap();
            run_mixer(
                receiver,
                producer,
                buffered,
                Arc::default(),
                Arc::default(),
                rate as u32,
                Arc::new(RecordedEvents::default()),
                shutdown,
                Arc::default(),
                bail,
                Arc::default(),
            );
        }
    });
    let stat = stat_receiver.recv_timeout(Duration::from_secs(2)).unwrap();
    let underruns = Arc::new(AtomicU64::new(0));
    commands
        .send(Command::ObserveUnderruns(underruns.clone()))
        .unwrap();
    let (reply, loaded) = crossbeam_channel::bounded(1);
    commands
        .send(Command::Load {
            request: transition_source(&path),
            reply,
        })
        .unwrap();
    loaded
        .recv_timeout(Duration::from_secs(2))
        .unwrap()
        .unwrap();
    bail.store(false, Ordering::Release); // acknowledge the load like the device callback
    commands.send(Command::Play).unwrap();

    // Grow the adaptive target through its normal underrun observer. At 44.1 kHz,
    // a one-second ring holds 86 whole 512-frame chunks and 68 spare frames.
    let chunk = super::super::voice::CHUNK_FRAMES;
    let deadline = Instant::now() + Duration::from_secs(2);
    while consumer.slots() / 2 <= rate - chunk {
        assert!(
            Instant::now() < deadline,
            "one-second output ring never filled"
        );
        underruns.fetch_add(1, Ordering::Relaxed);
        std::thread::sleep(Duration::from_millis(5));
    }
    let filled = consumer.slots();
    let start = Instant::now();
    let before = cpu_time(&stat);
    std::thread::sleep(Duration::from_millis(400));
    let used = cpu_time(&stat) - before;
    let elapsed = start.elapsed();
    let taken = consumer.read_chunk(chunk * 2).unwrap();
    taken.commit_all();
    buffered.fetch_sub(chunk as u64, Ordering::Relaxed);
    let deadline = Instant::now() + Duration::from_secs(2);
    while consumer.slots() < filled && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    let refilled = consumer.slots() >= filled;
    shutdown.store(true, Ordering::Release);
    worker.join().unwrap();
    std::fs::remove_file(path).unwrap();
    eprintln!("blocked mixer consumed {used:?} CPU in {elapsed:?}");
    assert!(used < elapsed / 4, "mixer spun waiting for ring space");
    assert!(
        refilled,
        "mixer did not resume after the callback drained a chunk"
    );
}
