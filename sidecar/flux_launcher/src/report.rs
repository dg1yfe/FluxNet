//! What the launcher tells the operator: the station writes why it did not
//! start, or what it runs without, to `last-error.txt`
//! (`FluxCore.StartError`), next to its config or, if that folder is not
//! writable, in `%LOCALAPPDATA%\FluxNet`. Plain file logic, testable anywhere.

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
    fresh_text(files, since).filter(|text| !is_warning(text))
}

/// What the running station has warned of since `since`.
pub fn fresh_warning(files: &[PathBuf], since: SystemTime) -> Option<String> {
    fresh_text(files, since).filter(|text| is_warning(text))
}

fn is_warning(text: &str) -> bool {
    text.lines().next().is_some_and(|l| l.contains(WARNING))
}

/// The text of the newest of `files` written since `since`; an older one is a
/// past start's and is left alone.
fn fresh_text(files: &[PathBuf], since: SystemTime) -> Option<String> {
    // file times are coarser than the clock
    let since = since - Duration::from_secs(2);
    let (_, newest) = files
        .iter()
        .filter_map(|f| Some((std::fs::metadata(f).ok()?.modified().ok()?, f)))
        .filter(|(written, _)| *written >= since)
        .max_by_key(|(written, _)| *written)?;
    let text = String::from_utf8_lossy(&std::fs::read(newest).ok()?).into_owned();
    Some(shorten(&text, newest))
}

fn shorten(text: &str, file: &Path) -> String {
    let mut shown: String = text.chars().take(MAX_CHARS).collect();
    if shown.len() < text.len() {
        shown.push_str(" ...");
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
        assert_eq!(fresh_text(&files, SystemTime::now()), None);

        std::fs::write(&files[1], "mycall is not a callsign").unwrap();
        let shown = fresh_text(&files, SystemTime::now()).unwrap();
        assert!(shown.starts_with("mycall is not a callsign"), "{shown}");
        assert!(shown.contains("last-error.txt"), "{shown}");

        // the same file, seen by a later start
        let later = SystemTime::now() + Duration::from_secs(60);
        assert_eq!(fresh_text(&files, later), None);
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
        assert!(fresh_warning(&files, start)
            .unwrap()
            .contains("no FlexNet API"));
        assert_eq!(fresh_error(&files, start), None);

        std::fs::write(
            &files[0],
            "2027-01-01 12:00:01 FluxNet did not start.\r\n\r\nno callsign",
        )
        .unwrap();
        assert!(fresh_error(&files, start).unwrap().contains("no callsign"));
        assert_eq!(fresh_warning(&files, start), None);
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
