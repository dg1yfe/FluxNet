//! What the launcher has to know before it starts a station: the console's port,
//! and whether the Windows service is there. Plain logic, testable anywhere.

/// The web console's port: `FLUX_WEB_PORT`, else 8080, as the station takes it.
pub fn console_port(flux_web_port: Option<&str>) -> u16 {
    flux_web_port.and_then(|p| p.parse().ok()).unwrap_or(8080)
}

/// The installed FluxNet service.
#[derive(Clone, Copy)]
pub struct Service {
    /// Windows starts it by itself.
    pub auto: bool,
    /// It is running, or on its way up or down.
    pub running: bool,
}

#[derive(Debug, PartialEq)]
pub enum Start {
    /// Start a station.
    Now,
    /// The service is the station: start none.
    ServiceRuns,
    /// It will be, in some minutes: the user decides.
    Ask,
}

/// What the launcher does about starting a station of its own.
pub fn tray_start(service: Option<Service>) -> Start {
    match service {
        Some(s) if s.running => Start::ServiceRuns,
        Some(s) if s.auto => Start::Ask,
        _ => Start::Now,
    }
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

    fn service(auto: bool, running: bool) -> Option<Service> {
        Some(Service { auto, running })
    }

    #[test]
    fn a_tray_station_does_not_take_the_services_ports_unasked() {
        assert_eq!(tray_start(None), Start::Now);
        // starts with Windows, a few minutes after it: not yet there
        assert_eq!(tray_start(service(true, false)), Start::Ask);
        // there already: a second station could not run beside it
        assert_eq!(tray_start(service(true, true)), Start::ServiceRuns);
        assert_eq!(tray_start(service(false, true)), Start::ServiceRuns);
        // installed, started by hand only
        assert_eq!(tray_start(service(false, false)), Start::Now);
    }
}
