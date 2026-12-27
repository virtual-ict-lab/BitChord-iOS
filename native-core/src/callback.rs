//! The host's callback, and the bridge that turns mixer events into calls on it.

use crate::mixer::{EngineEvents, TrackInfo};
use crate::records::{PlaybackState, TrackEndReason, TrackInfoRec};
use std::sync::{Arc, Mutex};

/// Engine events delivered from the mixer thread — implementors must hop to
/// the main thread as needed.
#[uniffi::export(callback_interface)]
pub trait EngineCallback: Send + Sync {
    fn on_state_changed(&self, state: PlaybackState);
    fn on_track_ended(&self, reason: TrackEndReason, source: String);
    fn on_error(&self, message: String);
    /// The incoming track became audible — current-track metadata flips here.
    fn on_handoff(&self, info: TrackInfoRec);
    fn on_duration_changed(&self, seconds: f64);
}

/// Fan-out cell: the mixer holds this and forwards events to whatever
/// callback is registered (registration may happen before or after start).
#[derive(Default)]
pub(super) struct SharedEvents {
    inner: Mutex<Option<Arc<dyn EngineCallback>>>,
    pub(super) source_errors: Mutex<Vec<crate::SourceErrorRec>>,
}

impl SharedEvents {
    pub(super) fn register(&self, callback: Box<dyn EngineCallback>) {
        // The foreign callback's destructor can itself call back into the engine.
        let previous = self.inner.lock().unwrap().replace(Arc::from(callback));
        drop(previous);
    }

    fn callback(&self) -> Option<Arc<dyn EngineCallback>> {
        // Never invoke host code while holding the registration lock. A callback
        // may register a replacement, and the current call must retain its target.
        self.inner.lock().unwrap().clone()
    }
}

impl EngineEvents for SharedEvents {
    fn state_changed(&self, state: PlaybackState) {
        if let Some(callback) = self.callback() {
            callback.on_state_changed(state);
        }
    }
    fn track_ended(&self, reason: TrackEndReason, source: String) {
        if let Some(callback) = self.callback() {
            callback.on_track_ended(reason, source);
        }
    }
    fn error(&self, message: String) {
        if let Some(callback) = self.callback() {
            callback.on_error(message);
        }
    }
    fn source_error(&self, source: String, message: String) {
        let mut errors = self.source_errors.lock().unwrap();
        if errors.len() >= 16 {
            errors.remove(0);
        }
        errors.push(crate::SourceErrorRec { source, message });
    }
    fn handoff(&self, info: TrackInfo) {
        if let Some(callback) = self.callback() {
            callback.on_handoff(TrackInfoRec {
                title: info.title,
                artist: info.artist,
                source: info.source,
                duration_seconds: info.duration_seconds,
                codec: info.codec,
                sample_rate: info.sample_rate,
                bit_depth: info.bit_depth,
                channels: info.channels,
                kbps: info.kbps,
            });
        }
    }
    fn duration_changed(&self, seconds: f64) {
        if let Some(callback) = self.callback() {
            callback.on_duration_changed(seconds);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn callback_can_change_its_own_registration() {
        struct Listener(std::sync::Weak<SharedEvents>);
        impl EngineCallback for Listener {
            fn on_state_changed(&self, _: PlaybackState) {
                let events = self.0.upgrade().unwrap();
                let mut slot = events.inner.try_lock().expect("callback held the registration lock");
                slot.take();
            }
            fn on_track_ended(&self, _: TrackEndReason, _: String) {}
            fn on_error(&self, _: String) {}
            fn on_handoff(&self, _: TrackInfoRec) {}
            fn on_duration_changed(&self, _: f64) {}
        }

        let events = Arc::new(SharedEvents::default());
        events.register(Box::new(Listener(Arc::downgrade(&events))));
        events.state_changed(PlaybackState::Playing);
        assert!(events.callback().is_none());
    }

    #[test]
    fn source_errors_are_bounded_and_keep_the_failing_voice_identity() {
        let events = SharedEvents::default();
        for index in 0..20 {
            events.source_error(format!("voice-{index}"), "decoder failed".into());
        }
        let queue = events.source_errors.lock().unwrap();
        assert_eq!(queue.len(), 16);
        assert_eq!(queue.first().unwrap().source, "voice-4");
        assert_eq!(queue.last().unwrap().source, "voice-19");
    }
}
