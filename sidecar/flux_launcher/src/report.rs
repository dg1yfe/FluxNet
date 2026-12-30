//! What the launcher tells the operator when the station ends with an error:
//! the station writes why it did not start to `last-error.txt`
//! (`FluxCore.StartError`), next to its config or, if that folder is not
//! writable, in `%LOCALAPPDATA%\FluxNet`. Plain file logic, testable anywhere.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

const FILE_NAME: &str = "last-error.txt";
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

/// The text of the newest of `files` written since `since`; an older one is a
/// past start's and is left alone.
pub fn fresh_text(files: &[PathBuf], since: SystemTime) -> Option<String> {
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
    fn a_long_text_is_cut_on_a_character_boundary() {
        let long = "ä".repeat(MAX_CHARS + 10);
        let shown = shorten(&long, Path::new("f"));
        assert_eq!(shown.matches('ä').count(), MAX_CHARS);
        assert!(shown.contains(" ..."));
    }
}
