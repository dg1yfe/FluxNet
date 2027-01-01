//! What the launcher has to know before it starts a station: the console's port. Plain logic, testable anywhere.

/// The web console's port: `FLUX_WEB_PORT`, else 8080, as the station takes it.
pub fn console_port(flux_web_port: Option<&str>) -> u16 {
    flux_web_port.and_then(|p| p.parse().ok()).unwrap_or(8080)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_console_is_on_8080_unless_flux_web_port_says_otherwise() {
        assert_eq!(console_port(None), 8080);
        assert_eq!(console_port(Some("9000")), 9000);
        assert_eq!(console_port(Some("")), 8080);
        assert_eq!(console_port(Some("web")), 8080);
    }
}
