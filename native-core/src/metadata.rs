//! Metadata reads via lofty (spec §4) — used by LocalMusicView's scanner and
//! the Now Playing artwork fallback. Tag *writing* for downloads lands at
//! milestone 9 behind the same crate.

use std::borrow::Cow;

use lofty::config::{ParseOptions, WriteOptions};
use lofty::picture::{MimeType, Picture, PictureType};
use lofty::prelude::*;
use lofty::probe::Probe;
use lofty::tag::Tag;

use crate::TrackMetadata;

pub fn read_track_metadata(path: &str) -> Option<TrackMetadata> {
    read_track_metadata_impl(path, true)
}

pub fn read_track_metadata_summary(path: &str) -> Option<TrackMetadata> {
    read_track_metadata_impl(path, false)
}

fn read_track_metadata_impl(path: &str, include_artwork: bool) -> Option<TrackMetadata> {
    let mut tagged = Probe::open(path)
        .ok()?
        .options(ParseOptions::new().read_cover_art(include_artwork))
        .read()
        .ok()?;
    let properties = tagged.properties();
    let duration = properties.duration().as_secs_f64();

    let tag = tagged.primary_tag().or_else(|| tagged.first_tag());
    let text = |f: fn(&Tag) -> Option<Cow<'_, str>>| -> String {
        tag.and_then(f).map(|s| s.into_owned()).unwrap_or_default()
    };

    // "3" and "3/12" both mean the third track; a non-numeric or absent tag
    // is the same as none.
    let track_number = parse_track_number(tag.and_then(|t| t.get_string(ItemKey::TrackNumber)));

    let mut result = TrackMetadata {
        title: text(Tag::title),
        artist: text(Tag::artist),
        album: text(Tag::album),
        duration_seconds: duration,
        artwork: Vec::new(),
        track_number,
    };
    if include_artwork {
        let source = tag.map(Tag::tag_type);
        result.artwork = source
            .and_then(|kind| tagged.tag_mut(kind))
            .and_then(take_cover)
            .unwrap_or_default();
    }
    Some(result)
}

fn take_cover(tag: &mut Tag) -> Option<Vec<u8>> {
    // A back cover or a file icon can precede the front cover. Move the
    // selected artwork out of Lofty instead of cloning the full-resolution data.
    let index = tag
        .pictures()
        .iter()
        .position(|picture| {
            picture.pic_type() == PictureType::CoverFront && !picture.data().is_empty()
        })
        .or_else(|| {
            tag.pictures()
                .iter()
                .position(|picture| !picture.data().is_empty())
        })?;
    Some(tag.remove_picture(index).into_data())
}

fn cover_mime(artwork: &[u8]) -> Option<MimeType> {
    if artwork.starts_with(&[0xff, 0xd8, 0xff]) {
        Some(MimeType::Jpeg)
    } else if artwork.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some(MimeType::Png)
    } else {
        None
    }
}

fn parse_track_number(value: Option<&str>) -> u32 {
    value
        .and_then(|value| value.split('/').next())
        .and_then(|value| value.trim().parse::<u32>().ok())
        .unwrap_or(0)
}

/// Write ID3/Vorbis/MP4 tags onto a downloaded file (spec §4).
pub fn write_track_tags(
    path: &str,
    title: &str,
    artist: &str,
    album: &str,
    artwork: &[u8],
) -> bool {
    let mut tagged = match Probe::open(path).and_then(|p| p.read()) {
        Ok(t) => t,
        Err(_) => {
            log::warn!("tag write: could not read audio file");
            return false;
        }
    };
    let tag = if let Some(existing) = tagged.primary_tag_mut() {
        existing
    } else {
        let tag_type = tagged.primary_tag_type();
        tagged.insert_tag(Tag::new(tag_type));
        match tagged.primary_tag_mut() {
            Some(t) => t,
            None => return false,
        }
    };
    tag.set_title(title.to_string());
    tag.set_artist(artist.to_string());
    if !album.is_empty() {
        tag.set_album(album.to_string());
    }
    // Downloads normalize images to JPEG or PNG. Other data must not
    // replace an existing cover with an invalid image labeled as PNG.
    if let Some(mime) = cover_mime(artwork) {
        let picture = Picture::unchecked(artwork.to_vec())
            .pic_type(PictureType::CoverFront)
            .mime_type(mime)
            .build();
        tag.remove_picture_type(PictureType::CoverFront);
        tag.push_picture(picture);
    }
    match tagged.save_to_path(path, WriteOptions::default()) {
        Ok(()) => true,
        Err(_) => {
            log::warn!("tag write: could not save audio file");
            false
        }
    }
}

/// Quick directory scan: returns paths of files with audio-ish extensions.
/// Deep format probing happens on load; this keeps folder scans instant.
pub fn looks_like_audio(path: &std::path::Path) -> bool {
    matches!(
        path.extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase())
            .as_deref(),
        Some(
            "mp3"
                | "flac"
                | "m4a"
                | "mp4"
                | "aac"
                | "ogg"
                | "opus"
                | "wav"
                | "aiff"
                | "aif"
                | "wma"
                | "webm"
        )
    )
}

/// ReplayGain is a gain referenced to the ReplayGain calibration, not a LUFS
/// measurement. YouTube's relative loudness never enters this tag path.
#[derive(Default, Debug, Clone)]
pub struct ReplayGain {
    pub track_db: Option<f64>,
    pub album_db: Option<f64>,
    pub track_peak: Option<f64>,
    pub album_peak: Option<f64>,
}
pub fn read_replay_gain(path: &str) -> ReplayGain {
    let Some(tagged) = Probe::open(path).ok().and_then(|p| {
        p.options(ParseOptions::new().read_cover_art(false))
            .read()
            .ok()
    }) else {
        return ReplayGain::default();
    };
    let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) else {
        return ReplayGain::default();
    };
    let value = |key| {
        tag.get_string(key)
            .and_then(|v| v.trim().trim_end_matches("dB").trim().parse::<f64>().ok())
            .filter(|v| v.is_finite())
    };
    ReplayGain {
        track_db: value(lofty::tag::ItemKey::ReplayGainTrackGain),
        album_db: value(lofty::tag::ItemKey::ReplayGainAlbumGain),
        track_peak: value(lofty::tag::ItemKey::ReplayGainTrackPeak),
        album_peak: value(lofty::tag::ItemKey::ReplayGainAlbumPeak),
    }
}
impl ReplayGain {
    pub fn gain_db(&self, mode: crate::LoudnessMode) -> Option<f64> {
        // Zero or negative peak tags do not describe a usable amplitude.
        // Filter before selecting the fallback, otherwise a zero album peak
        // hides a valid track peak and defeats the clipping limit.
        let valid_peak = |p: &f64| p.is_finite() && *p > 0.0;
        let track_peak = self.track_peak.filter(valid_peak);
        let album_peak = self.album_peak.filter(valid_peak);
        let (db, peak) = match mode {
            crate::LoudnessMode::Off => return None,
            crate::LoudnessMode::Track => (self.track_db, track_peak),
            crate::LoudnessMode::Album => match self.album_db.filter(|db| db.is_finite()) {
                Some(db) => (Some(db), album_peak.or(track_peak)),
                None => (self.track_db, track_peak.or(album_peak)),
            },
        };
        let mut db = db.filter(|db| db.is_finite())?.clamp(-15.0, 15.0);
        if let Some(peak) = peak {
            db = db.min(-0.5 - 20.0 * peak.log10());
        }
        Some(db)
    }
}

#[cfg(test)]
mod track_number_tests {
    use super::*;

    #[test]
    fn front_cover_wins_over_an_earlier_back_cover() {
        let mut tag = Tag::new(lofty::tag::TagType::Id3v2);
        for (ty, data) in [
            (PictureType::CoverBack, vec![1]),
            (PictureType::CoverFront, vec![2]),
        ] {
            tag.push_picture(Picture::unchecked(data).pic_type(ty).build());
        }
        assert_eq!(take_cover(&mut tag), Some(vec![2]));
        assert_eq!(take_cover(&mut tag), Some(vec![1]));
        assert_eq!(take_cover(&mut tag), None);
    }

    #[test]
    fn summary_preserves_metadata_without_returning_cover_bytes() {
        let source =
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/seek-tone.m4a");
        let path =
            std::env::temp_dir().join(format!("bitchord-summary-{}.m4a", std::process::id()));
        std::fs::copy(source, &path).unwrap();
        let cover = [0xff, 0xd8, 0xff, 0xe0, 0x01, 0x02];
        assert!(write_track_tags(
            path.to_str().unwrap(),
            "Cover test",
            "Artist",
            "Album",
            &cover
        ));
        let full = read_track_metadata(path.to_str().unwrap()).unwrap();
        let summary = read_track_metadata_summary(path.to_str().unwrap()).unwrap();
        assert_eq!(full.artwork, cover);
        assert!(summary.artwork.is_empty());
        assert_eq!(summary.title, full.title);
        assert_eq!(summary.artist, full.artist);
        assert_eq!(summary.album, full.album);
        assert_eq!(summary.duration_seconds, full.duration_seconds);
        assert_eq!(summary.track_number, full.track_number);
        assert!(write_track_tags(
            path.to_str().unwrap(),
            "Updated",
            "Artist",
            "Album",
            b"bad image"
        ));
        let updated = read_track_metadata(path.to_str().unwrap()).unwrap();
        assert_eq!(updated.title, "Updated");
        assert_eq!(updated.artwork, cover);
        std::fs::remove_file(path).unwrap();
    }

    /// The scanner's album order is the tag's track number, not the filename.
    #[test]
    fn a_tagged_track_number_reads_back() {
        let mut source = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        source.push("tests/fixtures/seek-tone.m4a");
        let dir = std::env::temp_dir().join("bitchord-track-number-test");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("numbered.m4a");
        std::fs::copy(&source, &path).unwrap();

        let mut tagged = Probe::open(&path).and_then(|p| p.read()).unwrap();
        if tagged.primary_tag().is_none() {
            let tag_type = tagged.primary_tag_type();
            tagged.insert_tag(Tag::new(tag_type));
        }
        tagged
            .primary_tag_mut()
            .unwrap()
            .insert_text(ItemKey::TrackNumber, "3".to_owned());
        tagged.save_to_path(&path, WriteOptions::default()).unwrap();
        let meta = read_track_metadata(path.to_str().unwrap()).unwrap();
        assert_eq!(meta.track_number, 3);
        std::fs::remove_file(&path).ok();
    }

    #[test]
    fn a_fraction_tag_reads_its_number_part() {
        assert_eq!(parse_track_number(Some("7/12")), 7);
        assert_eq!(parse_track_number(Some(" 7 / 12")), 7);
        assert_eq!(parse_track_number(Some("unknown")), 0);
    }

    #[test]
    fn an_untagged_file_reports_zero() {
        let mut source = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        source.push("tests/fixtures/seek-tone.m4a");
        let dir = std::env::temp_dir().join("bitchord-track-number-test");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("bare.m4a");
        std::fs::copy(&source, &path).unwrap();

        let meta = read_track_metadata(path.to_str().unwrap()).unwrap();
        assert_eq!(meta.track_number, 0);
        std::fs::remove_file(&path).ok();
    }
}

#[cfg(test)]
mod loudness_tests {
    use super::*;
    use crate::{LoudnessMeasurement, LoudnessMode};
    #[test]
    fn album_gain_falls_back_to_track_and_respects_peak() {
        let tags = ReplayGain {
            track_db: Some(6.0),
            track_peak: Some(0.5),
            ..Default::default()
        };
        assert_eq!(tags.gain_db(LoudnessMode::Off), None);
        let track = tags.gain_db(LoudnessMode::Track).unwrap();
        assert!((track - 5.520599913).abs() < 1e-6);
        assert_eq!(tags.gain_db(LoudnessMode::Album), Some(track));
        let missing_album_gain = ReplayGain {
            album_peak: Some(0.1),
            ..tags.clone()
        };
        assert_eq!(missing_album_gain.gain_db(LoudnessMode::Album), Some(track));
        let album = ReplayGain {
            album_db: Some(-3.0),
            album_peak: Some(1.0),
            ..tags
        };
        assert_eq!(album.gain_db(LoudnessMode::Album), Some(-3.0));
    }
    #[test]
    fn unusable_peak_tags_do_not_mask_a_valid_fallback() {
        for invalid in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            let tags = ReplayGain {
                album_db: Some(6.0),
                album_peak: Some(invalid),
                track_peak: Some(1.0),
                ..Default::default()
            };
            assert_eq!(tags.gain_db(LoudnessMode::Album), Some(-0.5));
            let fallback = ReplayGain {
                track_db: Some(6.0),
                track_peak: Some(invalid),
                album_peak: Some(1.0),
                ..Default::default()
            };
            assert_eq!(fallback.gain_db(LoudnessMode::Album), Some(-0.5));
        }
    }

    #[test]
    fn measured_lufs_and_relative_loudness_have_distinct_gain_semantics() {
        let measurement = LoudnessMeasurement {
            track_lufs: -20.0,
            album_lufs: Some(-16.0),
            true_peak_dbtp: Some(-8.0),
        };
        assert_eq!(measurement.gain_db(LoudnessMode::Track), Some(6.0));
        assert_eq!(measurement.gain_db(LoudnessMode::Album), Some(2.0));
        assert_eq!(measurement.gain_db(LoudnessMode::Off), None);
        assert_eq!(
            crate::mixer::loudness_gain(Some(-20.0), true),
            (1.0, Some(0.0))
        );
    }
}
