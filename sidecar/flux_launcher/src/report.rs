//! What the launcher tells the operator: the station writes why it did not
//! start, or what it runs without, to `last-error.txt`
//! (`FluxCore.StartError`), next to its config or, if that folder is not
//! writable, in `%LOCALAPPDATA%\FluxNet`. Plain file logic, testable anywhere.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const FILE_NAME: &str = "last-error.txt";
/// In the first line of a running station's warnings.
const WARNING: &str = "FluxNet is running, with a warning.";
/// A message box has no scroll bar.
const MAX_CHARS: usize = 1500;

/// Where the station may have written, the preferred place first.
pub fn error_files(config: &Path, local_app_data: Option<&Path>) -> Vec<PathBuf> {
    let mut files = Vec::new();
    if let Some(dir) = config.parent() {
        files.push(dir.join(FILE_NAME));
    }
    if let Some(dir) = local_app_data {
        files.push(dir.join("FluxNet").join(FILE_NAME));
    }
    files
}

/// Why the station did not start, if it said so since `since`.
pub fn fresh_error(files: &[PathBuf], since: SystemTime) -> Option<String> {
    let (text, file) = fresh_text(files, since)?;
    (!is_warning(&text)).then(|| shorten(&text, &file))
}

/// The warnings of a running station that have been shown.
#[derive(Default)]
pub struct Shown(HashSet<String>);

impl Shown {
    /// The box to show now: what the running station has warned of since
    /// `since`, the newest first, if one of these warnings has not been shown
    /// yet. One the station takes back brings no box.
    pub fn news(&mut self, files: &[PathBuf], since: SystemTime) -> Option<String> {
        let (text, file) = fresh_text(files, since)?;
        if !is_warning(&text) {
            return None;
        }
        let mut entries = entries(&text);
        let mut new = false;
        for entry in &entries {
            new |= self.0.insert(entry.clone());
        }
        entries.reverse();
        new.then(|| shorten(&entries.join("\n\n"), &file))
    }
}

/// The warnings of the file one by one, in the order written.
fn entries(text: &str) -> Vec<String> {
    let mut entries: Vec<String> = Vec::new();
    for line in text.lines() {
        if entries.is_empty() || line.contains(WARNING) {
            entries.push(String::new());
        }
        if let Some(entry) = entries.last_mut() {
            entry.push_str(line);
            entry.push('\n');
        }
    }
    entries.iter().map(|e| e.trim_end().to_string()).collect()
}

fn is_warning(text: &str) -> bool {
    text.lines().next().is_some_and(|l| l.contains(WARNING))
}

/// The newest of `files` written since `since`, and its text; an older one is a
/// past start's and is left alone.
fn fresh_text(files: &[PathBuf], since: SystemTime) -> Option<(String, PathBuf)> {
    // file times are coarser than the clock
    let since = since - Duration::from_secs(2);
    let (_, newest) = files
        .iter()
        .filter_map(|f| Some((std::fs::metadata(f).ok()?.modified().ok()?, f)))
        .filter(|(written, _)| *written >= since)
        .max_by_key(|(written, _)| *written)?;
    let text = String::from_utf8_lossy(&std::fs::read(newest).ok()?).into_owned();
    Some((text, newest.clone()))
}

fn shorten(text: &str, file: &Path) -> String {
    let mut shown: String = text.chars().take(MAX_CHARS).collect();
    if shown.len() < text.len() {
        shown.push_str(" ...\n\nmore in last-error.txt");
    }
    format!("{}\n\n({})", shown.trim_end(), file.display())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("flux_launcher-{}-{name}", std::process::id()));
        std::fs::create_dir_all(d.join("FluxNet")).unwrap();
        d
    }

    #[test]
    fn looks_next_to_the_config_and_in_local_app_data() {
        let files = error_files(
            Path::new("/opt/fluxnet/station.toml"),
            Some(Path::new("/l")),
        );
        assert_eq!(
            files,
            [
                PathBuf::from("/opt/fluxnet/last-error.txt"),
                PathBuf::from("/l/FluxNet/last-error.txt")
            ]
        );
    }

    #[test]
    fn shows_only_what_was_written_since_the_start() {
        let d = dir("fresh");
        let files = error_files(&d.join("station.toml"), Some(&d));
        assert_eq!(fresh_error(&files, SystemTime::now()), None);

        std::fs::write(&files[1], "mycall is not a callsign").unwrap();
        let shown = fresh_error(&files, SystemTime::now()).unwrap();
        assert!(shown.starts_with("mycall is not a callsign"), "{shown}");
        assert!(shown.contains("last-error.txt"), "{shown}");

        // the same file, seen by a later start
        let later = SystemTime::now() + Duration::from_secs(60);
        assert_eq!(fresh_error(&files, later), None);
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_warning_is_not_taken_for_a_failed_start() {
        let d = dir("warning");
        let files = error_files(&d.join("station.toml"), None);
        let start = SystemTime::now();

        std::fs::write(
            &files[0],
            "2027-01-01 12:00:00 FluxNet is running, with a warning.\r\n\r\nno FlexNet API",
        )
        .unwrap();
        assert!(Shown::default()
            .news(&files, start)
            .unwrap()
            .contains("no FlexNet API"));
        assert_eq!(fresh_error(&files, start), None);

        std::fs::write(
            &files[0],
            "2027-01-01 12:00:01 FluxNet did not start.\r\n\r\nno callsign",
        )
        .unwrap();
        assert!(fresh_error(&files, start).unwrap().contains("no callsign"));
        assert_eq!(Shown::default().news(&files, start), None);
        std::fs::remove_dir_all(d).unwrap();
    }

    /// An entry as the station writes it.
    fn entry(second: u8, message: &str) -> String {
        format!(
            "2027-01-01 12:00:{second:02} FluxNet is running, with a warning.\r\n\r\n\
             {message}\r\n\r\nConfig: station.toml\r\n\r\n"
        )
    }

    #[test]
    fn the_newest_warning_comes_first_and_the_box_says_there_is_more() {
        let d = dir("newest");
        let files = error_files(&d.join("station.toml"), None);
        let start = SystemTime::now();
        let old = entry(1, &format!("the old one {}", "x".repeat(MAX_CHARS)));
        std::fs::write(&files[0], old + &entry(2, "the new one")).unwrap();

        let text = Shown::default().news(&files, start).unwrap();
        let new = text.find("the new one").expect("the newest is cut off");
        assert!(new < text.find("the old one").unwrap(), "{text}");
        assert!(text.contains("more in last-error.txt"), "{text}");
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn only_a_new_warning_brings_the_box_again() {
        let d = dir("again");
        let files = error_files(&d.join("station.toml"), None);
        let start = SystemTime::now();
        let mut shown = Shown::default();

        std::fs::write(&files[0], entry(1, "one") + &entry(2, "two")).unwrap();
        let text = shown.news(&files, start).unwrap();
        assert!(!text.contains("more in last-error.txt"), "{text}");
        assert_eq!(shown.news(&files, start), None);

        // one has recovered and was taken out
        std::fs::write(&files[0], entry(2, "two")).unwrap();
        assert_eq!(shown.news(&files, start), None);

        // and fails again later
        std::fs::write(&files[0], entry(2, "two") + &entry(3, "one")).unwrap();
        assert!(shown.news(&files, start).unwrap().contains("one"));
        std::fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn a_long_text_is_cut_on_a_character_boundary() {
        let long = "ä".repeat(MAX_CHARS + 10);
        let shown = shorten(&long, Path::new("f"));
        assert_eq!(shown.matches('ä').count(), MAX_CHARS);
        assert!(shown.contains(" ..."));
    }
}
